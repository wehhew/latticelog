#!/usr/bin/env python3
"""Reproducible bare-engine Wasm release size probe for `wehhew/latticelog`.

Builds two isolated foreign-library probes in a temporary workspace referencing
the local `datalog/` module (without modifying any tracked repository files):
  1. `probe_with_typed`: full public API including `@json.FromJson` (`query_typed`)
     on a mixed `Int`/`Int64` struct.
  2. `probe_no_i64_fromjson`: full public API using zero-JSON `RowView`/`FromRow`
     (`query_typed_rows`) without pulling `Int64::from_json`.

Reports exact byte counts and decimal KB (`1 KB = 1,000 B`) for both raw
`--release --strip` `.wasm` outputs and deterministic `gzip` (`compresslevel=9`,
`mtime=0`) across `wasm-gc` and `wasm`.
"""

from __future__ import annotations

import argparse
import gzip
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zlib

REPO_ROOT = Path(__file__).resolve().parents[1]
DATALOG_DIR = REPO_ROOT / "datalog"

_MOON_PKG = """\
import {
  "moonbitlang/core/json",
  "wehhew/latticelog",
}

pkgtype(kind: "foreign_library")
"""

_PROBE_WITH_TYPED = """\
#derive(@json.FromJson)
struct SampleRow {
  k : String
  a : Int
  b : Int64
}

struct RowDto {
  k : String
  a : Int
  b : Int64
}

impl @latticelog.FromRow for RowDto with from_row(rv) {
  {
    k: rv.get_str(0),
    a: rv.get_int32(1),
    b: rv.get_int64(2),
  }
}

#export_name("run_probe")
pub fn run_probe(mode : Int) -> Int {
  let cfg = @latticelog.EngineConfig::new(
    widen_delay=2,
    narrow_iterations=4,
    widen_thresholds=[0L, 64L],
    enable_provenance=true,
  )
  let eng = @latticelog.Engine::new(config=cfg)
  try {
    let ver_len = @latticelog.version().length()
    let s1 = @latticelog.validate_program("rel P(x: Int).")
    let s2 = @latticelog.validate_program_with(
      "lat C(k: Str; v: MyLat).",
      custom_lattices=["MyLat"],
      custom_fns=[("my_fn", 1, true)],
    )
    eng.register_lattice(
      "MyLat",
      @latticelog.LatticeOps::new(
        join=(x, _y) => x,
        leq=(x, y) => x == y,
        widen=(x, _y) => x,
        narrow=(x, _y) => x,
      ),
    )
    eng.register_fn("my_fn", 1, is_monotone=true, args => args[0])
    eng.load_program(
      (
        #|lat Loop(k: Str; r: Interval).
        #|Loop("i"; iv(0, 0)).
        #|Loop("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Loop("i"; r).
        #|rel Row(k: Str, a: Int, b: Int).
        #|rel Tag(k: Str, s: Str).
        #|rel Out(k: Str, cnt: Int, joined: Set).
        #|Out(k, cnt, cs) :-
        #|  Tag(k, raw),
        #|  let low = str_lower(str_trim(raw)),
        #|  let sp = str_split_set(low, ","),
        #|  is_subset(set["a"], sp),
        #|  let p = parse_int("42"),
        #|  let ts = to_str(p),
        #|  str_ends_with(ts, "2"),
        #|  let cnt = agg count_distinct(raw) over Tag(k, raw),
        #|  let cs = agg collect_set(raw) over Tag(k, raw).
      ),
    )
    ignore(eng.add_fact("Row", [Str("x"), Int(1L), Int(2L)]))
    let rows_j : @json.Json = @json.parse("[{\\"k\\":\\"a\\",\\"a\\":1,\\"b\\":2}]") catch {
      _ => @json.Json::array([])
    }
    ignore(eng.load_json_rows("Row", rows_j))
    ignore(eng.load_json_str_rows("Row", "[{\\"k\\":\\"b\\",\\"a\\":3,\\"b\\":4}]"))
    ignore(eng.load_json_str_rows("Tag", "[{\\"k\\":\\"a\\",\\"s\\":\\" A,B \\"}]"))
    let spec = @latticelog.ShredSpec::new([
      @latticelog.ShredRule::new(
        path=[EachElem],
        rel="Row",
        cols=[Coalesce([Field("k"), Const(Str("z"))]), Field("a"), Field("b")],
      ),
    ])
    ignore(eng.load_json_shred(rows_j, spec))
    ignore(eng.load_json_str_shred("[{\\"k\\":\\"c\\",\\"a\\":5,\\"b\\":6}]", spec))
    ignore(eng.load_json_doc(rows_j, prefix="d_"))
    ignore(eng.load_json_str_doc("{\\"x\\":1}"))
    let st = eng.run()
    let rows = eng.query("Loop")
    let mut acc = ver_len +
      s1.rule_count +
      s2.rule_count +
      st.total_facts() +
      st.narrowing_applied() +
      rows.length() +
      eng.explain_plan().rule_count +
      eng.stats().proof_nodes()
    eng.query_rows("Row", rv => {
      acc = acc + rv.len() + rv.get_int32(1)
      ignore(rv.to_values())
    })
    let typed_rows : Array[RowDto] = eng.query_typed_rows("Row")
    acc = acc + typed_rows.length()
    if mode >= 0 {
      let typed_json : Array[SampleRow] = eng.query_typed(
        "Row",
        int_encoding=@latticelog.JsonIntEncoding::AsNumber,
      )
      acc = acc + typed_json.length()
    }
    let qj = eng.query_json("Row")
    let dag1 = eng.explain("Loop", [Str("i")])
    let key_j : @json.Json = @json.Json::array([@json.Json::string("i")])
    let dag2 = eng.explain_json("Loop", key_j)
    let dag3 = eng.explain_json_str("Loop", "[\\"i\\"]")
    let c = eng.fork()
    ignore(c.retract("Row", [Str("x"), Int(1L), Int(2L)]))
    ignore(c.retract_key("Row", [Str("a"), Int(1L), Int(2L)]))
    ignore(c.retract_key_json("Row", key_j))
    ignore(c.retract_key_json_str("Row", "[\\"b\\", 3, 4]"))
    c.clear_derived()
    c.reset()
    let vs = @latticelog.Value::Int(1L).to_string()
    acc +
    qj.stringify().length() +
    vs.length() +
    (if dag1 is Some(_) { 1 } else { 0 }) +
    (if dag2 is Some(_) { 1 } else { 0 }) +
    (if dag3 is Some(_) { 1 } else { 0 }) +
    (if c.is_aborted() { 1 } else { 0 })
  } catch {
    e => e.format_diagnostic().length()
  }
}
"""

_PROBE_NO_I64_FROMJSON = """\
struct RowDto {
  k : String
  a : Int
  b : Int64
}

impl @latticelog.FromRow for RowDto with from_row(rv) {
  {
    k: rv.get_str(0),
    a: rv.get_int32(1),
    b: rv.get_int64(2),
  }
}

#export_name("run_probe")
pub fn run_probe(mode : Int) -> Int {
  let cfg = @latticelog.EngineConfig::new(
    widen_delay=2,
    narrow_iterations=4,
    widen_thresholds=[0L, 64L],
    enable_provenance=true,
  )
  let eng = @latticelog.Engine::new(config=cfg)
  try {
    let ver_len = @latticelog.version().length()
    let s1 = @latticelog.validate_program("rel P(x: Int).")
    let s2 = @latticelog.validate_program_with(
      "lat C(k: Str; v: MyLat).",
      custom_lattices=["MyLat"],
      custom_fns=[("my_fn", 1, true)],
    )
    eng.register_lattice(
      "MyLat",
      @latticelog.LatticeOps::new(
        join=(x, _y) => x,
        leq=(x, y) => x == y,
        widen=(x, _y) => x,
        narrow=(x, _y) => x,
      ),
    )
    eng.register_fn("my_fn", 1, is_monotone=true, args => args[0])
    eng.load_program(
      (
        #|lat Loop(k: Str; r: Interval).
        #|Loop("i"; iv(0, 0)).
        #|Loop("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Loop("i"; r).
        #|rel Row(k: Str, a: Int, b: Int).
        #|rel Tag(k: Str, s: Str).
        #|rel Out(k: Str, cnt: Int, joined: Set).
        #|Out(k, cnt, cs) :-
        #|  Tag(k, raw),
        #|  let low = str_lower(str_trim(raw)),
        #|  let sp = str_split_set(low, ","),
        #|  is_subset(set["a"], sp),
        #|  let p = parse_int("42"),
        #|  let ts = to_str(p),
        #|  str_ends_with(ts, "2"),
        #|  let cnt = agg count_distinct(raw) over Tag(k, raw),
        #|  let cs = agg collect_set(raw) over Tag(k, raw).
      ),
    )
    ignore(eng.add_fact("Row", [Str("x"), Int(1L), Int(2L)]))
    let rows_j : @json.Json = @json.parse("[{\\"k\\":\\"a\\",\\"a\\":1,\\"b\\":2}]") catch {
      _ => @json.Json::array([])
    }
    ignore(eng.load_json_rows("Row", rows_j))
    ignore(eng.load_json_str_rows("Row", "[{\\"k\\":\\"b\\",\\"a\\":3,\\"b\\":4}]"))
    ignore(eng.load_json_str_rows("Tag", "[{\\"k\\":\\"a\\",\\"s\\":\\" A,B \\"}]"))
    let spec = @latticelog.ShredSpec::new([
      @latticelog.ShredRule::new(
        path=[EachElem],
        rel="Row",
        cols=[Coalesce([Field("k"), Const(Str("z"))]), Field("a"), Field("b")],
      ),
    ])
    ignore(eng.load_json_shred(rows_j, spec))
    ignore(eng.load_json_str_shred("[{\\"k\\":\\"c\\",\\"a\\":5,\\"b\\":6}]", spec))
    ignore(eng.load_json_doc(rows_j, prefix="d_"))
    ignore(eng.load_json_str_doc("{\\"x\\":1}"))
    let st = eng.run()
    let rows = eng.query("Loop")
    let mut acc = ver_len +
      s1.rule_count +
      s2.rule_count +
      st.total_facts() +
      st.narrowing_applied() +
      rows.length() +
      eng.explain_plan().rule_count +
      eng.stats().proof_nodes() +
      mode
    eng.query_rows("Row", rv => {
      acc = acc + rv.len() + rv.get_int32(1)
      ignore(rv.to_values())
    })
    let typed_rows : Array[RowDto] = eng.query_typed_rows("Row")
    acc = acc + typed_rows.length()
    let qj = eng.query_json("Row")
    let dag1 = eng.explain("Loop", [Str("i")])
    let key_j : @json.Json = @json.Json::array([@json.Json::string("i")])
    let dag2 = eng.explain_json("Loop", key_j)
    let dag3 = eng.explain_json_str("Loop", "[\\"i\\"]")
    let c = eng.fork()
    ignore(c.retract("Row", [Str("x"), Int(1L), Int(2L)]))
    ignore(c.retract_key("Row", [Str("a"), Int(1L), Int(2L)]))
    ignore(c.retract_key_json("Row", key_j))
    ignore(c.retract_key_json_str("Row", "[\\"b\\", 3, 4]"))
    c.clear_derived()
    c.reset()
    let vs = @latticelog.Value::Int(1L).to_string()
    acc +
    qj.stringify().length() +
    vs.length() +
    (if dag1 is Some(_) { 1 } else { 0 }) +
    (if dag2 is Some(_) { 1 } else { 0 }) +
    (if dag3 is Some(_) { 1 } else { 0 }) +
    (if c.is_aborted() { 1 } else { 0 })
  } catch {
    e => e.format_diagnostic().length()
  }
}
"""


def _read_datalog_version() -> str:
    text = (DATALOG_DIR / "moon.mod").read_text(encoding="utf-8")
    m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.MULTILINE)
    if not m:
        raise RuntimeError("failed to parse version from datalog/moon.mod")
    return m.group(1)


def _read_uleb128(data: bytes, pos: int) -> tuple[int, int]:
    val = 0
    shift = 0
    while True:
        b = data[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return val, pos
        shift += 7


def _parse_wasm_sections(data: bytes) -> dict[str, int]:
    info: dict[str, int] = {}
    if data[:4] != b"\x00asm":
        return info
    pos = 8
    n = len(data)
    while pos < n:
        sec_id = data[pos]
        pos += 1
        sec_len, pos = _read_uleb128(data, pos)
        sec_end = pos + sec_len
        if sec_id == 1:
            count, _ = _read_uleb128(data, pos)
            info["type_entries"] = count
            info["type_sec_bytes"] = sec_len
        elif sec_id == 3:
            count, _ = _read_uleb128(data, pos)
            info["func_count"] = count
        elif sec_id == 10:
            info["code_sec_bytes"] = sec_len
        elif sec_id == 11:
            info["data_sec_bytes"] = sec_len
        pos = sec_end
    return info


def _write_lf(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text.replace("\r\n", "\n"), encoding="utf-8", newline="\n")


def measure() -> dict[str, dict[str, int | float]]:
    version = _read_datalog_version()
    moonc_ver = subprocess.run(
        ["moonc", "-v"], capture_output=True, text=True, encoding="utf-8", check=True
    ).stdout.strip()

    with tempfile.TemporaryDirectory(prefix="latticelog_wasm_probe_") as tmp:
        root = Path(tmp)
        datalog_posix = DATALOG_DIR.resolve().as_posix()
        _write_lf(
            root / "moon.work",
            f'members = [\n  "{datalog_posix}",\n  "./with_typed",\n  "./no_i64_fromjson",\n]\n',
        )
        for subdir, pkg_name, probe_src in (
            ("with_typed", "probe_with_typed", _PROBE_WITH_TYPED),
            ("no_i64_fromjson", "probe_no_i64_fromjson", _PROBE_NO_I64_FROMJSON),
        ):
            _write_lf(
                root / subdir / "moon.mod",
                f'name = "local/{pkg_name}"\nversion = "0.1.0"\nimport {{\n  "wehhew/latticelog@{version}",\n}}\n',
            )
            _write_lf(root / subdir / "moon.pkg", _MOON_PKG)
            _write_lf(root / subdir / "probe.mbt", probe_src)

        results: dict[str, dict[str, int | float]] = {}
        for target in ("wasm-gc", "wasm"):
            proc = subprocess.run(
                ["moon", "-C", str(root), "build", "--release", "--strip", "--target", target],
                capture_output=True,
                text=True,
                encoding="utf-8",
            )
            if proc.returncode != 0:
                print(proc.stdout, file=sys.stderr)
                print(proc.stderr, file=sys.stderr)
                raise SystemExit(f"moon build failed for {target} (rc={proc.returncode})")

            for pkg_name in ("probe_with_typed", "probe_no_i64_fromjson"):
                wasm_path = (
                    root
                    / "_build"
                    / target
                    / "release"
                    / "build"
                    / "local"
                    / pkg_name
                    / f"{pkg_name}.wasm"
                )
                if not wasm_path.exists():
                    matches = list(
                        (root / "_build" / target / "release" / "build").rglob(f"{pkg_name}.wasm")
                    )
                    if not matches:
                        raise SystemExit(f"missing wasm artifact for {pkg_name} ({target})")
                    wasm_path = matches[0]
                raw = wasm_path.read_bytes()
                gz = gzip.compress(raw, compresslevel=9, mtime=0)
                sec = _parse_wasm_sections(raw)
                results[f"{pkg_name}:{target}"] = {
                    "raw_bytes": len(raw),
                    "raw_kb_dec": round(len(raw) / 1000.0, 1),
                    "gzip_bytes": len(gz),
                    "gzip_kb_dec": round(len(gz) / 1000.0, 1),
                    **sec,
                }

    return {
        "_meta": {
            "version": version,
            "moonc": moonc_ver,
            "zlib": getattr(zlib, "ZLIB_RUNTIME_VERSION", zlib.ZLIB_VERSION),
            "gzip_spec": "python gzip.compress(raw, compresslevel=9, mtime=0)",
            "kb_unit": "decimal (1 KB = 1,000 B)",
        },
        **results,
    }


def check_wasm_gc_budgets(
    results: dict[str, dict[str, int | float]],
    *,
    max_raw_kb: float | None = None,
    max_gz_kb: float | None = None,
    probe_key: str = "probe_with_typed:wasm-gc",
) -> list[str]:
    """Checks `probe_with_typed:wasm-gc` sizes against optional decimal-KB budgets."""
    errors: list[str] = []
    if max_raw_kb is None and max_gz_kb is None:
        return errors
    entry = results.get(probe_key)
    if not entry:
        return [f"missing expected probe entry {probe_key!r}"]
    raw_kb = float(entry["raw_kb_dec"])
    gz_kb = float(entry["gzip_kb_dec"])
    if max_raw_kb is not None and raw_kb > max_raw_kb:
        diff = raw_kb - max_raw_kb
        errors.append(
            f"{probe_key} raw size {raw_kb:.1f} KB exceeded budget {max_raw_kb:.1f} KB (+{diff:.1f} KB)"
        )
    if max_gz_kb is not None and gz_kb > max_gz_kb:
        diff = gz_kb - max_gz_kb
        errors.append(
            f"{probe_key} gzip-9 size {gz_kb:.1f} KB exceeded budget {max_gz_kb:.1f} KB (+{diff:.1f} KB)"
        )
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Measure bare-engine Wasm release sizes.")
    parser.add_argument("--json-out", type=Path, help="Optional path to write JSON results.")
    parser.add_argument(
        "--max-wasm-gc-raw-kb",
        type=float,
        default=None,
        help="Optional decimal-KB budget ceiling for probe_with_typed:wasm-gc raw size.",
    )
    parser.add_argument(
        "--max-wasm-gc-gz-kb",
        type=float,
        default=None,
        help="Optional decimal-KB budget ceiling for probe_with_typed:wasm-gc gzip-9 size.",
    )
    args = parser.parse_args(argv)

    res = measure()
    meta = res["_meta"]
    print(
        f"=== wehhew/latticelog@{meta['version']} Wasm Probe ({meta['moonc']}) ===\n"
        f"  compression: {meta['gzip_spec']} (zlib {meta['zlib']}) | unit: {meta['kb_unit']}\n"
        f"  note: raw .wasm bytes are OS-independent; gzip bytes depend on host zlib build."
    )
    for k, v in res.items():
        if k == "_meta":
            continue
        print(
            f"  {k:32s}  raw={v['raw_bytes']:7d} B ({v['raw_kb_dec']:5.1f} KB)"
            f"  gzip={v['gzip_bytes']:7d} B ({v['gzip_kb_dec']:5.1f} KB)"
            f"  funcs={v.get('func_count', '?')}  code={v.get('code_sec_bytes', '?')} B"
        )
    if args.json_out:
        args.json_out.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8", newline="\n")

    budget_errors = check_wasm_gc_budgets(
        res,
        max_raw_kb=args.max_wasm_gc_raw_kb,
        max_gz_kb=args.max_wasm_gc_gz_kb,
    )
    if budget_errors:
        print("Wasm size budget check FAILED:", file=sys.stderr)
        for err in budget_errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    if args.max_wasm_gc_raw_kb is not None or args.max_wasm_gc_gz_kb is not None:
        print(
            f"Wasm size budget check PASSED "
            f"(raw <= {args.max_wasm_gc_raw_kb} KB, gz <= {args.max_wasm_gc_gz_kb} KB)."
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
