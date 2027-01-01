#!/usr/bin/env python3
"""Dogfooding CI self-audit runner powered by `wehhew/latticelog`.

Extracts structured JSON facts from the repository (packages, publish manifest,
`datalog/*.mbt` call graph, and bilingual docs/link graph), feeds them into the
compiled `tools/ci_audit` JS ESM module via `scripts/run_ci_audit.mjs`, prints
causal `explain()` Proof DAGs for any blocking violations, writes a Markdown
health dashboard to `$GITHUB_STEP_SUMMARY`, and exits non-zero on failure.

Zero external Python dependencies (Python 3 stdlib only).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import posixpath
import re
import subprocess
import sys
from pathlib import Path
from typing import Any
from urllib.parse import quote as _url_quote

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_RUNNER = REPO_ROOT / "scripts" / "run_ci_audit.mjs"
DEFAULT_MODULE = (
    REPO_ROOT
    / "tools"
    / "ci_audit"
    / "_build"
    / "js"
    / "debug"
    / "build"
    / "wehhew"
    / "ci_audit"
    / "ci_audit.js"
)

# Canonical bottom-up architectural layer ranks for `datalog/*.mbt`.
# Any newly added production file not listed here gets rank 99 so callers
# cannot silently create reverse dependencies without updating the layer map.
FILE_LAYER_RANKS: dict[str, int] = {
    "error.mbt": 0,
    "ast.mbt": 0,
    "config.mbt": 0,
    "arith.mbt": 1,
    "builtins.mbt": 1,
    "lexer.mbt": 2,
    "value.mbt": 2,
    "check_types.mbt": 2,
    "parser.mbt": 3,
    "value_ops.mbt": 3,
    "e006.mbt": 3,
    "json_codec.mbt": 3,
    "check.mbt": 4,
    "row_view.mbt": 4,
    "table.mbt": 5,
    "index.mbt": 5,
    "plan.mbt": 6,
    "eval.mbt": 6,
    "provenance.mbt": 7,
    "engine.mbt": 8,
    "ingest.mbt": 9,
    "narrow.mbt": 9,
    "exec.mbt": 9,
    "json_shred.mbt": 10,
    "json_rows.mbt": 10,
    "lib.mbt": 11,
    "extends.mbt": 11,
}

# Common MoonBit core/stdlib method names that must NOT be heuristically matched
# across unrelated types unless the receiver type is statically known.
STDLIB_METHODS: frozenset[str] = frozenset(
    {
        "new",
        "default",
        "empty",
        "length",
        "len",
        "is_empty",
        "push",
        "pop",
        "get",
        "set",
        "unsafe_get",
        "unsafe_set",
        "clear",
        "copy",
        "clone",
        "contains",
        "remove",
        "iter",
        "iter2",
        "map",
        "filter",
        "fold",
        "sort",
        "sort_by",
        "binary_search",
        "rev",
        "reverse",
        "append",
        "to_string",
        "to_int",
        "to_int64",
        "to_double",
        "to_uint",
        "to_uint64",
        "to_array",
        "to_bytes",
        "to_json",
        "from_json",
        "stringify",
        "parse",
        "equal",
        "compare",
        "hash",
        "output",
        "write_string",
        "write_char",
        "reinterpret_as_int",
        "reinterpret_as_uint",
        "reinterpret_as_int64",
        "reinterpret_as_uint64",
        "reinterpret_as_double",
        "from_int",
        "from_int64",
        "view",
        "sub",
        "split",
        "trim",
        "has_prefix",
        "has_suffix",
        "find",
        "abs",
        "min",
        "max",
        "is_nan",
        "is_inf",
        "is_finite",
        "make",
        "makei",
        "resize",
        "shrink_to_fit",
        "reserve",
        "capacity",
        "blit",
        "fill",
        "each",
        "eachi",
        "any",
        "all",
        "unwrap",
        "unwrap_or",
        "is_none",
        "is_some",
        "code_unit_at",
        "charcode_at",
        "get_char",
        "lexical_compare",
        "to_values",
    }
)

_ABORT_GUARD_NAMES: tuple[str, ...] = (
    "Engine::ensure_not_aborted",
    "DatalogError::engine_aborted",
)

_IMPORT_BLOCK_RX = re.compile(
    r'\bimport\s*\{([^}]*)\}(?:\s*for\s*"([^"]+)")?',
    re.S,
)
_QUOTED_STR_RX = re.compile(r'"([^"]+)"')
_STRUCT_HDR_RX = re.compile(
    r"^(?:pub(?:\([^)]*\))?\s+|priv\s+)?struct\s+([A-Z][A-Za-z0-9_]*)(?:\[[^\]]*\])?\s*\{",
    re.M,
)
_FIELD_DECL_RX = re.compile(
    r"^\s*(?:pub(?:\([^)]*\))?\s+|priv\s+)?(?:mut\s+)?([a-z_][A-Za-z0-9_]*)\s*:\s*([^\n]+)",
    re.M,
)
_FN_HDR_RX = re.compile(
    r"^(?:(pub(?:\([^)]*\))?)\s+|priv\s+)?fn(?:\[[^\]]*\])?\s+"
    r"(?:([A-Za-z_][A-Za-z0-9_]*)::)?([a-z_][A-Za-z0-9_]*)\s*\(",
    re.M,
)
_PARAM_TYPE_RX = re.compile(
    r"\b([a-z_][A-Za-z0-9_]*)\s*~?\s*:\s*(?:Array|FixedArray|ArrayView|Option)?\s*(?:\[)?\s*([A-Z][A-Za-z0-9_]*)"
)
_LET_TYPED_RX = re.compile(
    r"\blet\s+(?:mut\s+)?([a-z_][A-Za-z0-9_]*)\s*:\s*([A-Z][A-Za-z0-9_]*)"
)
_FOR_SELF_FIELD_RX = re.compile(
    r"\bfor\s+([a-z_][A-Za-z0-9_]*)\s+in\s+self\.([a-z_][A-Za-z0-9_]*)\b"
)
_LET_SELF_FIELD_RX = re.compile(
    r"\blet\s+(?:mut\s+)?([a-z_][A-Za-z0-9_]*)\s*=\s*self\.([a-z_][A-Za-z0-9_]*)\b"
)
_QUAL_CALL_RX = re.compile(r"\b([A-Z][A-Za-z0-9_]*)::([a-z_][A-Za-z0-9_]*)\s*\(")
_DOT_CALL_RX = re.compile(
    r"(?:(\b[a-z_][A-Za-z0-9_]*)(?:\.([a-z_][A-Za-z0-9_]*))?\s*)?\.([a-z_][A-Za-z0-9_]*)\s*\("
)
_FREE_CALL_RX = re.compile(r"(?<![.\w:@])([a-z_][A-Za-z0-9_]*)\s*\(")
_MD_LINK_RX = re.compile(r"!?\[(?:[^\[\]]|\[[^\]]*\])*\]\(([^)\n]+)\)")
_MD_REF_DEF_RX = re.compile(r"^\s*\[([^\]]+)\]:\s*(\S+)", re.M)
_MKDOCS_NAV_ITEM_RX = re.compile(r"^\s*-\s+[^:#\n]+:\s*([^\s#]+\.md)\s*$")


# ---------------------------------------------------------------------------
# 1. MoonBit Package & Manifest Parsers
# ---------------------------------------------------------------------------


def _strip_line_comments(text: str) -> str:
    return re.sub(r"//[^\n]*", "", text)


def parse_moon_mod_imports_with_lines(text: str) -> list[tuple[str, int]]:
    """Extract `(module_name, 1_based_line)` pairs from `import { ... }` blocks in `moon.mod`."""
    cleaned = _strip_line_comments(text)
    deps: list[tuple[str, int]] = []
    for match in _IMPORT_BLOCK_RX.finditer(cleaned):
        body = match.group(1)
        body_start_line = cleaned[: match.start(1)].count("\n") + 1
        for offset, line in enumerate(body.splitlines()):
            m = _QUOTED_STR_RX.search(line)
            if not m:
                continue
            raw = m.group(1).strip()
            mod_name = raw.split("@", 1)[0].strip()
            if mod_name:
                deps.append((mod_name, body_start_line + offset))
    return deps


def parse_moon_mod_imports(text: str) -> list[str]:
    """Extract module names from `import { ... }` blocks in `moon.mod`."""
    return [dep for dep, _line in parse_moon_mod_imports_with_lines(text)]


def parse_moon_pkg_imports_with_lines(text: str) -> list[tuple[str, str, int]]:
    """Extract `(pkg_path, scope, 1_based_line)` tuples from `moon.pkg` (`prod` vs `wbtest`/`test`)."""
    cleaned = _strip_line_comments(text)
    out: list[tuple[str, str, int]] = []
    for match in _IMPORT_BLOCK_RX.finditer(cleaned):
        body = match.group(1)
        body_start_line = cleaned[: match.start(1)].count("\n") + 1
        scope = (match.group(2) or "prod").strip()
        for offset, line in enumerate(body.splitlines()):
            m = _QUOTED_STR_RX.search(line)
            if not m:
                continue
            pkg = m.group(1).strip()
            if pkg:
                out.append((pkg, scope, body_start_line + offset))
    return out


def parse_moon_pkg_imports(text: str) -> list[tuple[str, str]]:
    """Extract `(pkg_path, scope)` pairs from `moon.pkg` (`prod` vs `wbtest`/`test`)."""
    return [(pkg, scope) for pkg, scope, _line in parse_moon_pkg_imports_with_lines(text)]


def parse_package_list_output(stdout: str) -> list[str]:
    """Parse normalized POSIX file paths from `moon -C datalog package --list`."""
    skip_prefixes = (
        "Running ",
        "Finished.",
        "Check passed",
        "Package to ",
        "Warning:",
        "Error:",
    )
    files: list[str] = []
    for raw_line in stdout.splitlines():
        line = raw_line.strip()
        if not line or any(line.startswith(pre) for pre in skip_prefixes):
            continue
        norm = line.replace("\\", "/")
        while norm.startswith("./"):
            norm = norm[2:]
        if norm:
            files.append(norm)
    return files


def _read_moon_mod_name(moon_mod_path: Path) -> str:
    text = _strip_line_comments(moon_mod_path.read_text(encoding="utf-8"))
    m = re.search(r'\bname\s*=\s*"([^"]+)"', text)
    if not m:
        raise RuntimeError(f"Could not find `name = ...` in {moon_mod_path}")
    return m.group(1).strip()


def extract_pkg_facts_with_locations(
    repo_root: Path,
    *,
    publish_files: list[str] | None = None,
) -> tuple[dict[str, list[dict[str, Any]]], dict[tuple[str, str, str], tuple[str, int]]]:
    """Extract `ProdPkg`, `PkgDep`, and `PublishFile` facts plus `(src, dst, scope) -> (file, line)`."""
    datalog_dir = repo_root / "datalog"
    root_mod = _read_moon_mod_name(datalog_dir / "moon.mod")

    prod_pkgs: set[str] = set()
    pkg_deps: set[tuple[str, str, str]] = set()
    pkg_dep_lines: dict[tuple[str, str, str], tuple[str, int]] = {}

    # Module-level imports from datalog/moon.mod (should be empty for zero-dep core)
    for dep, lineno in parse_moon_mod_imports_with_lines(
        (datalog_dir / "moon.mod").read_text(encoding="utf-8")
    ):
        key = (root_mod, dep, "prod")
        pkg_deps.add(key)
        pkg_dep_lines.setdefault(key, ("datalog/moon.mod", lineno))

    # Package-level imports from datalog/**/moon.pkg
    for pkg_file in sorted(datalog_dir.rglob("moon.pkg")):
        rel_dir = pkg_file.parent.relative_to(datalog_dir).as_posix()
        if "_build" in rel_dir.split("/") or ".mooncakes" in rel_dir.split("/"):
            continue
        pkg_name = root_mod if rel_dir == "." else f"{root_mod}/{rel_dir}"
        pkg_rel_posix = pkg_file.relative_to(repo_root).as_posix()
        prod_pkgs.add(pkg_name)
        for dep, scope, lineno in parse_moon_pkg_imports_with_lines(
            pkg_file.read_text(encoding="utf-8")
        ):
            key = (pkg_name, dep, scope)
            pkg_deps.add(key)
            pkg_dep_lines.setdefault(key, (pkg_rel_posix, lineno))

    if publish_files is None:
        proc = subprocess.run(
            ["moon", "-C", str(datalog_dir), "package", "--list"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"`moon -C datalog package --list` failed (rc={proc.returncode}):\n"
                f"{proc.stdout}\n{proc.stderr}"
            )
        publish_files = parse_package_list_output(proc.stdout)

    facts = {
        "ProdPkg": [{"pkg": p} for p in sorted(prod_pkgs)],
        "PkgDep": [
            {"src": s, "dst": d, "scope": sc}
            for (s, d, sc) in sorted(pkg_deps)
        ],
        "PublishFile": [{"path": p} for p in sorted(set(publish_files))],
    }
    return facts, pkg_dep_lines


def extract_pkg_facts(
    repo_root: Path,
    *,
    publish_files: list[str] | None = None,
) -> dict[str, list[dict[str, Any]]]:
    """Extract `ProdPkg`, `PkgDep`, and `PublishFile` facts from `datalog/`."""
    facts, _lines = extract_pkg_facts_with_locations(repo_root, publish_files=publish_files)
    return facts


# ---------------------------------------------------------------------------
# 2. MoonBit Lexer & Call-Graph Extractor (`datalog/*.mbt`)
# ---------------------------------------------------------------------------


def strip_mbt_comments_and_strings(src: str) -> str:
    """Strip MoonBit comments and string/char literals while preserving line
    numbers AND preserving executable code inside `\\{...}` interpolations."""
    out: list[str] = []
    i = 0
    n = len(src)
    # Stack of active `\{...}` interpolation brace depths inside `"..."` strings
    interp_stack: list[int] = []

    def resume_double_quoted_string() -> None:
        nonlocal i
        while i < n and src[i] != "\n":
            if src[i] == "\\" and i + 1 < n:
                if src[i + 1] == "{":
                    out.append("  ")
                    i += 2
                    interp_stack.append(1)
                    return
                out.append("  ")
                i += 2
            elif src[i] == '"':
                out.append(" ")
                i += 1
                return
            else:
                out.append(" ")
                i += 1

    while i < n:
        ch = src[i]

        # Line comment: // ...
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue

        # Multiline raw (#|) or interpolated ($|) string lines
        if ch in ("#", "$") and i + 1 < n and src[i + 1] == "|":
            is_interp_ml = ch == "$"
            out.append("  ")
            i += 2
            while i < n and src[i] != "\n":
                if is_interp_ml and src[i] == "\\" and i + 1 < n and src[i + 1] == "{":
                    out.append("  ")
                    i += 2
                    depth = 1
                    while i < n and depth > 0 and src[i] != "\n":
                        c2 = src[i]
                        if c2 == "{":
                            depth += 1
                            out.append("{")
                            i += 1
                        elif c2 == "}":
                            depth -= 1
                            out.append("}" if depth > 0 else " ")
                            i += 1
                        elif c2 == '"':
                            out.append(" ")
                            i += 1
                            while i < n and src[i] != "\n":
                                if src[i] == "\\" and i + 1 < n:
                                    out.append("  ")
                                    i += 2
                                elif src[i] == '"':
                                    out.append(" ")
                                    i += 1
                                    break
                                else:
                                    out.append(" ")
                                    i += 1
                        else:
                            out.append(c2)
                            i += 1
                else:
                    out.append(" ")
                    i += 1
            continue

        # Char literal: '...'
        if ch == "'":
            out.append(" ")
            i += 1
            while i < n and src[i] != "\n":
                if src[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                elif src[i] == "'":
                    out.append(" ")
                    i += 1
                    break
                else:
                    out.append(" ")
                    i += 1
            continue

        # Double-quoted string: "..." (may open a `\{...}` interpolation)
        if ch == '"':
            out.append(" ")
            i += 1
            resume_double_quoted_string()
            continue

        # Track brace nesting inside `\{ ... }` string interpolations
        if interp_stack:
            if ch == "{":
                interp_stack[-1] += 1
                out.append(ch)
                i += 1
                continue
            if ch == "}":
                interp_stack[-1] -= 1
                if interp_stack[-1] == 0:
                    interp_stack.pop()
                    out.append(" ")
                    i += 1
                    resume_double_quoted_string()
                    continue
                out.append(ch)
                i += 1
                continue

        out.append(ch)
        i += 1

    return "".join(out)


def _find_matching_brace(text: str, open_idx: int) -> int:
    depth = 0
    for k in range(open_idx, len(text)):
        c = text[k]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return k
    return len(text) - 1


def _extract_struct_field_types(clean_sources: dict[str, str]) -> dict[tuple[str, str], str]:
    """Map `(StructName, field_name) -> ElementOrFieldTypeName` for receiver resolution."""
    fields: dict[tuple[str, str], str] = {}
    for clean in clean_sources.values():
        for sm in _STRUCT_HDR_RX.finditer(clean):
            struct_name = sm.group(1)
            open_brace = sm.end() - 1
            close_brace = _find_matching_brace(clean, open_brace)
            body = clean[open_brace + 1 : close_brace]
            for fm in _FIELD_DECL_RX.finditer(body):
                fname = fm.group(1)
                type_expr = fm.group(2).strip()
                # Extract inner element type for Array[T] / FixedArray[T] / Option[T], else leading type
                inner = re.search(
                    r"\b(?:Array|FixedArray|ArrayView|Option)\s*\[\s*([A-Z][A-Za-z0-9_]*)",
                    type_expr,
                )
                if inner:
                    fields[(struct_name, fname)] = inner.group(1)
                else:
                    lead = re.match(r"([A-Z][A-Za-z0-9_]*)", type_expr)
                    if lead:
                        fields[(struct_name, fname)] = lead.group(1)
    return fields


def extract_mbt_facts_with_locations(
    datalog_dir: Path,
    *,
    layer_ranks: dict[str, int] | None = None,
) -> tuple[
    dict[str, list[dict[str, Any]]],
    dict[str, tuple[str, int]],
    dict[tuple[str, str], tuple[str, int]],
]:
    """Extract `ProdFile`, `FnDef`, `FnCall`, `AbortGuard` plus `FnDef`/`FnCall` line side-maps."""
    ranks = layer_ranks if layer_ranks is not None else FILE_LAYER_RANKS
    prod_files = sorted(
        p
        for p in datalog_dir.glob("*.mbt")
        if not (p.name.endswith("_wbtest.mbt") or p.name.endswith("_test.mbt"))
    )

    clean_sources: dict[str, str] = {}
    prod_file_rows: list[dict[str, Any]] = []
    for p in prod_files:
        raw = p.read_text(encoding="utf-8")
        total_lines = len(raw.splitlines())
        clean_sources[p.name] = strip_mbt_comments_and_strings(raw)
        prod_file_rows.append(
            {
                "file": p.name,
                "rank": ranks.get(p.name, 99),
                "total_lines": total_lines,
            }
        )

    struct_fields = _extract_struct_field_types(clean_sources)

    # Pass 1: collect all function definitions + exact 1-based declaration & body start lines
    fn_records: list[tuple[str, str, str, str | None, bool, int, str, str, int, int]] = []
    by_qual: dict[str, str] = {}
    by_free: dict[str, tuple[str, str]] = {}
    by_method: dict[str, list[tuple[str, str, str]]] = {}
    fn_def_lines: dict[str, tuple[str, int]] = {}

    for fname, clean in clean_sources.items():
        matches = list(_FN_HDR_RX.finditer(clean))
        for idx, m in enumerate(matches):
            is_pub = m.group(1) is not None
            ty = m.group(2)
            short_name = m.group(3)
            qual = f"{ty}::{short_name}" if ty else short_name
            decl_line = clean[: m.start()].count("\n") + 1
            next_start = matches[idx + 1].start() if idx + 1 < len(matches) else len(clean)
            chunk = clean[m.start() : next_start]
            brace_idx = chunk.find("{")
            if brace_idx != -1:
                end_brace = _find_matching_brace(chunk, brace_idx)
                sig_text = chunk[:brace_idx]
                body_text = chunk[brace_idx : end_brace + 1]
                fn_lines = chunk[: end_brace + 1].count("\n") + 1
                body_base_line = decl_line + chunk[:brace_idx].count("\n")
            else:
                sig_text = chunk
                body_text = ""
                fn_lines = 1
                body_base_line = decl_line
            fn_records.append(
                (fname, qual, short_name, ty, is_pub, fn_lines, sig_text, body_text, decl_line, body_base_line)
            )
            by_qual[qual] = fname
            fn_def_lines.setdefault(qual, (f"datalog/{fname}", decl_line))
            if ty is None:
                by_free[short_name] = (fname, qual)
            else:
                by_method.setdefault(short_name, []).append((fname, qual, ty))

    # Pass 2: resolve calls inside each function body + exact 1-based call-site line numbers
    fn_calls: set[tuple[str, str]] = set()
    fn_call_lines: dict[tuple[str, str], tuple[str, int]] = {}

    def _record_call(src_file: str, src_q: str, dst_q: str, call_line: int) -> None:
        key = (src_q, dst_q)
        fn_calls.add(key)
        rel_path = f"datalog/{src_file}"
        prev = fn_call_lines.get(key)
        if prev is None or call_line < prev[1]:
            fn_call_lines[key] = (rel_path, call_line)

    for fname, src_qual, _short, src_ty, _is_pub, _lines, sig_text, body_text, _decl_line, body_base_line in fn_records:
        if not body_text:
            continue

        # Local receiver type map from parameters, typed `let`, and `self.<field>`
        var_types: dict[str, str] = {}
        if src_ty is not None:
            var_types["self"] = src_ty
        for pm in _PARAM_TYPE_RX.finditer(sig_text):
            var_types[pm.group(1)] = pm.group(2)
        for lm in _LET_TYPED_RX.finditer(body_text):
            var_types[lm.group(1)] = lm.group(2)
        if src_ty is not None:
            for fm in _FOR_SELF_FIELD_RX.finditer(body_text):
                ft = struct_fields.get((src_ty, fm.group(2)))
                if ft:
                    var_types[fm.group(1)] = ft
            for fm in _LET_SELF_FIELD_RX.finditer(body_text):
                ft = struct_fields.get((src_ty, fm.group(2)))
                if ft:
                    var_types[fm.group(1)] = ft

        # 2a. Explicit Type::method(...)
        for cm in _QUAL_CALL_RX.finditer(body_text):
            target = f"{cm.group(1)}::{cm.group(2)}"
            if target in by_qual:
                call_line = body_base_line + body_text[: cm.start()].count("\n")
                _record_call(fname, src_qual, target, call_line)

        # 2b. Receiver method calls: recv.method(...) or recv.field.method(...)
        for dm in _DOT_CALL_RX.finditer(body_text):
            recv = dm.group(1)
            mid_field = dm.group(2)
            meth = dm.group(3)
            cands = by_method.get(meth)
            if not cands:
                continue

            call_line = body_base_line + body_text[: dm.start()].count("\n")
            resolved_type: str | None = None
            if recv and recv in var_types:
                base_ty = var_types[recv]
                if mid_field:
                    resolved_type = struct_fields.get((base_ty, mid_field))
                else:
                    resolved_type = base_ty

            if resolved_type is not None:
                qual_target = f"{resolved_type}::{meth}"
                if qual_target in by_qual:
                    _record_call(fname, src_qual, qual_target, call_line)
                    continue

            if meth in STDLIB_METHODS:
                continue

            if len(cands) == 1:
                _record_call(fname, src_qual, cands[0][1], call_line)

        # 2c. Free function calls: name(...)
        for fm in _FREE_CALL_RX.finditer(body_text):
            nm = fm.group(1)
            if nm in by_free:
                call_line = body_base_line + body_text[: fm.start()].count("\n")
                _record_call(fname, src_qual, by_free[nm][1], call_line)

    fn_def_rows = [
        {
            "fn_name": qual,
            "file": fname,
            "is_pub": is_pub,
            "fn_lines": fn_lines,
        }
        for (fname, qual, _short, _ty, is_pub, fn_lines, _sig, _body, _dl, _bl) in fn_records
    ]
    abort_guard_rows = [
        {"fn_name": g} for g in _ABORT_GUARD_NAMES if g in by_qual
    ]

    facts = {
        "ProdFile": prod_file_rows,
        "FnDef": fn_def_rows,
        "FnCall": [{"caller": c, "callee": t} for (c, t) in sorted(fn_calls)],
        "AbortGuard": abort_guard_rows,
    }
    return facts, fn_def_lines, fn_call_lines


def extract_mbt_facts(
    datalog_dir: Path,
    *,
    layer_ranks: dict[str, int] | None = None,
) -> dict[str, list[dict[str, Any]]]:
    """Extract `ProdFile`, `FnDef`, `FnCall`, and `AbortGuard` from `datalog/*.mbt`."""
    facts, _fn_defs, _fn_calls = extract_mbt_facts_with_locations(
        datalog_dir, layer_ranks=layer_ranks
    )
    return facts


# ---------------------------------------------------------------------------
# 3. Docs Site & `mooncakes.io` Link Graph Extractor
# ---------------------------------------------------------------------------


def _strip_inline_code(line: str) -> str:
    """Remove inline backtick code spans so `[a](b)` in code is ignored."""
    out: list[str] = []
    i = 0
    n = len(line)
    while i < n:
        if line[i] == "`":
            tick_len = 0
            while i < n and line[i] == "`":
                tick_len += 1
                i += 1
            closing = "`" * tick_len
            end = line.find(closing, i)
            if end == -1:
                out.append("`" * tick_len)
            else:
                i = end + tick_len
        else:
            out.append(line[i])
            i += 1
    return "".join(out)


def extract_markdown_relative_links_with_lines(md_text: str) -> list[tuple[str, str, int]]:
    """Extract `(raw_target, clean_rel_path, 1_based_line)` relative links outside code blocks/spans."""
    links: list[tuple[str, str, int]] = []
    in_fence = False
    fence_char = ""
    fence_len = 0
    non_fenced_lines: list[str] = []

    for line in md_text.splitlines():
        stripped = line.lstrip()
        if not in_fence:
            m = re.match(r"^(`{3,}|~{3,})", stripped)
            if m:
                in_fence = True
                fence_char = m.group(1)[0]
                fence_len = len(m.group(1))
                non_fenced_lines.append("")
                continue
            non_fenced_lines.append(_strip_inline_code(line))
        else:
            if stripped.startswith(fence_char * fence_len) and stripped.strip(fence_char).strip() == "":
                in_fence = False
            non_fenced_lines.append("")
            continue

    def _handle_target(raw_spec: str, lineno: int) -> None:
        raw = raw_spec.strip()
        if raw.startswith("<") and ">" in raw:
            raw = raw[1 : raw.index(">")].strip()
        else:
            # Strip optional Markdown link title: (path "title")
            parts = raw.split()
            raw = parts[0] if parts else ""
        if not raw:
            return
        lower = raw.lower()
        if lower.startswith(("http://", "https://", "mailto:", "tel:", "data:", "#")):
            return
        # Strip #anchor and ?query
        clean = raw.split("#", 1)[0].split("?", 1)[0].strip()
        if not clean:
            return
        links.append((raw, clean, lineno))

    cleaned_body = "\n".join(non_fenced_lines)
    for m in _MD_LINK_RX.finditer(cleaned_body):
        lineno = cleaned_body[: m.start(1)].count("\n") + 1
        _handle_target(m.group(1), lineno)
    for m in _MD_REF_DEF_RX.finditer(cleaned_body):
        lineno = cleaned_body[: m.start(1)].count("\n") + 1
        _handle_target(m.group(2), lineno)
    return links


def extract_markdown_relative_links(md_text: str) -> list[tuple[str, str]]:
    """Extract `(raw_target, clean_rel_path)` relative links outside code blocks/spans."""
    return [(raw, clean) for raw, clean, _ln in extract_markdown_relative_links_with_lines(md_text)]


def map_mkdocs_site_path_to_repo(site_path: str) -> str | None:
    """Map an assembled MkDocs `nav:` path back to its repository source file."""
    p = site_path.strip().lstrip("/")
    direct_map = {
        "index.md": "README.md",
        "zh/index.md": "README.zh-CN.md",
        "reference/datalog.md": "datalog/README.md",
        "zh/reference/datalog.md": "docs/zh/datalog-reference.md",
        "reference/lattice.md": "datalog/lattice/README.md",
        "zh/reference/lattice.md": "docs/zh/lattice-reference.md",
        "contributing.md": "CONTRIBUTING.md",
        "zh/contributing.md": "docs/zh/contributing.md",
        # Generated dynamically by prepare_docs_site.py from .mbti files
        "reference/api-mbti.md": None,
        "zh/reference/api-mbti.md": None,
    }
    if p in direct_map:
        return direct_map[p]
    if p.startswith("guides/"):
        return "docs/" + p[len("guides/") :]
    if p.startswith("zh/guides/"):
        return "docs/zh/" + p[len("zh/guides/") :]
    return p


def parse_mkdocs_nav_pages(mkdocs_text: str) -> list[str]:
    """Parse `nav:` `.md` entries from `mkdocs.yml` using stdlib only."""
    in_nav = False
    pages: list[str] = []
    for line in mkdocs_text.splitlines():
        if re.match(r"^nav\s*:\s*$", line):
            in_nav = True
            continue
        if in_nav:
            if line and not line[0].isspace() and not line.lstrip().startswith("#"):
                break
            m = _MKDOCS_NAV_ITEM_RX.match(line)
            if m:
                pages.append(m.group(1).strip())
    return pages


def classify_doc_page(rel_posix: str) -> tuple[str, str] | None:
    """Classify a repository Markdown file into `(lang, paired_slug)`."""
    special = {
        "README.md": ("en", "index"),
        "README.zh-CN.md": ("zh", "index"),
        "CONTRIBUTING.md": ("en", "contributing"),
        "docs/zh/contributing.md": ("zh", "contributing"),
        "datalog/README.md": ("en", "datalog-reference"),
        "docs/zh/datalog-reference.md": ("zh", "datalog-reference"),
        "datalog/lattice/README.md": ("en", "lattice-reference"),
        "docs/zh/lattice-reference.md": ("zh", "lattice-reference"),
    }
    if rel_posix in special:
        return special[rel_posix]
    if rel_posix.startswith("docs/zh/") and rel_posix.endswith(".md"):
        return ("zh", "guide:" + rel_posix[len("docs/zh/") :])
    if rel_posix.startswith("docs/") and rel_posix.endswith(".md"):
        return ("en", "guide:" + rel_posix[len("docs/") :])
    return None


def extract_doc_facts_with_locations(
    repo_root: Path,
) -> tuple[dict[str, list[dict[str, Any]]], dict[tuple[str, str], int]]:
    """Extract `DocPage`, `DocHome`, `DocEntry`, `DocLink`, `PkgReadme` plus `(src, raw_target) -> line`."""
    candidates: list[str] = []
    for fixed in (
        "README.md",
        "README.zh-CN.md",
        "CONTRIBUTING.md",
        "datalog/README.md",
        "datalog/lattice/README.md",
    ):
        if (repo_root / fixed).is_file():
            candidates.append(fixed)
    docs_dir = repo_root / "docs"
    if docs_dir.is_dir():
        for p in sorted(docs_dir.rglob("*.md")):
            candidates.append(p.relative_to(repo_root).as_posix())

    doc_pages: list[dict[str, Any]] = []
    doc_links: set[tuple[str, str, str, bool]] = set()
    doc_link_lines: dict[tuple[str, str], int] = {}
    for rel in sorted(set(candidates)):
        cls = classify_doc_page(rel)
        if cls is None:
            continue
        lang, slug = cls
        doc_pages.append({"path": rel, "lang": lang, "slug": slug})

        text = (repo_root / rel).read_text(encoding="utf-8")
        src_dir = posixpath.dirname(rel)
        for raw_target, clean_rel, lineno in extract_markdown_relative_links_with_lines(text):
            joined = posixpath.join(src_dir, clean_rel) if src_dir else clean_rel
            resolved = posixpath.normpath(joined)
            if resolved.startswith("./"):
                resolved = resolved[2:]
            target_path = (repo_root / resolved).resolve()
            try:
                target_path.relative_to(repo_root.resolve())
                inside_repo = True
            except ValueError:
                inside_repo = False
            exists = inside_repo and target_path.exists()
            doc_links.add((rel, raw_target, resolved, exists))
            lk = (rel, raw_target)
            if lk not in doc_link_lines or lineno < doc_link_lines[lk]:
                doc_link_lines[lk] = lineno

    doc_homes = [
        {"path": h}
        for h in ("README.md", "README.zh-CN.md")
        if (repo_root / h).is_file()
    ]

    doc_entries: set[tuple[str, str]] = set()
    for h in doc_homes:
        doc_entries.add((h["path"], "root_readme"))

    mkdocs_path = repo_root / "mkdocs.yml"
    if mkdocs_path.is_file():
        for site_page in parse_mkdocs_nav_pages(mkdocs_path.read_text(encoding="utf-8")):
            repo_page = map_mkdocs_site_path_to_repo(site_page)
            if repo_page is not None:
                doc_entries.add((repo_page, "mkdocs_nav"))

    pkg_readmes = [
        {"path": p}
        for p in ("datalog/README.md", "datalog/lattice/README.md")
        if (repo_root / p).is_file()
    ]

    facts = {
        "DocPage": doc_pages,
        "DocHome": doc_homes,
        "DocEntry": [
            {"path": p, "source": src} for (p, src) in sorted(doc_entries)
        ],
        "DocLink": [
            {
                "src": s,
                "raw_target": r,
                "resolved_target": res,
                "target_exists": ex,
            }
            for (s, r, res, ex) in sorted(doc_links)
        ],
        "PkgReadme": pkg_readmes,
    }
    return facts, doc_link_lines


def extract_doc_facts(repo_root: Path) -> dict[str, list[dict[str, Any]]]:
    """Extract `DocPage`, `DocHome`, `DocEntry`, `DocLink`, and `PkgReadme`."""
    facts, _lines = extract_doc_facts_with_locations(repo_root)
    return facts


def extract_all_facts_with_locations(
    repo_root: Path,
    *,
    publish_files: list[str] | None = None,
) -> tuple[dict[str, list[dict[str, Any]]], dict[str, Any]]:
    """Extract all 12 structured JSON fact tables plus source line side-maps for SARIF."""
    facts: dict[str, list[dict[str, Any]]] = {}
    pkg_facts, pkg_dep_lines = extract_pkg_facts_with_locations(
        repo_root, publish_files=publish_files
    )
    mbt_facts, fn_def_lines, fn_call_lines = extract_mbt_facts_with_locations(
        repo_root / "datalog"
    )
    doc_facts, doc_link_lines = extract_doc_facts_with_locations(repo_root)
    facts.update(pkg_facts)
    facts.update(mbt_facts)
    facts.update(doc_facts)
    side_maps = {
        "pkg_dep_lines": pkg_dep_lines,
        "fn_def_lines": fn_def_lines,
        "fn_call_lines": fn_call_lines,
        "doc_link_lines": doc_link_lines,
    }
    return facts, side_maps


def extract_all_facts(
    repo_root: Path,
    *,
    publish_files: list[str] | None = None,
) -> dict[str, list[dict[str, Any]]]:
    """Extract all 12 structured JSON fact tables for `tools/ci_audit`."""
    facts, _side_maps = extract_all_facts_with_locations(
        repo_root, publish_files=publish_files
    )
    return facts


_DEFAULT_EXTRACT_ALL_FACTS = extract_all_facts


# ---------------------------------------------------------------------------
# 4. Node Execution, Causal Proof Formatting & Summary Dashboard
# ---------------------------------------------------------------------------


def execute_audit_facts(
    facts: dict[str, Any],
    *,
    runner_path: Path = DEFAULT_RUNNER,
    module_path: Path = DEFAULT_MODULE,
) -> dict[str, Any]:
    """Run the compiled `wehhew/latticelog` JS ESM audit module via Node."""
    payload = json.dumps(facts, ensure_ascii=False)
    proc = subprocess.run(
        ["node", str(runner_path), "--module", str(module_path)],
        input=payload,
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"Node CI audit runner failed (rc={proc.returncode}):\n"
            f"stdout: {proc.stdout}\nstderr: {proc.stderr}"
        )
    return json.loads(proc.stdout)


def format_proof_tree(dag: dict[str, Any] | None, *, max_depth: int = 12) -> str:
    """Render an `explain()` flat JSON Proof DAG as a compact causal tree."""
    if not isinstance(dag, dict) or "nodes" not in dag or "root" not in dag:
        return "  (no proof DAG available)"

    nodes = dag.get("nodes", {})
    root_id = str(dag.get("root"))
    lines: list[str] = []
    expanded: set[str] = set()

    def walk(nid: str, indent: int, depth: int) -> None:
        prefix = "  " * indent
        node = nodes.get(nid)
        if not isinstance(node, dict):
            lines.append(f"{prefix}- [#{nid}] <missing node>")
            return

        ntype = node.get("type", "Unknown")
        if nid in expanded:
            lines.append(f"{prefix}- [#{nid}] {ntype} (already expanded above)")
            return
        expanded.add(nid)

        if ntype == "EdbFact":
            rel = node.get("rel", "?")
            key = node.get("key", [])
            val = node.get("value")
            val_part = f"; {val}" if val is not None else ""
            lines.append(f"{prefix}- [#{nid}] EdbFact: {rel}({key}{val_part})")
        elif ntype == "RuleDerivation":
            rule_name = node.get("rule_name") or f"rule#{node.get('rule_id')}"
            head = node.get("head", {})
            rel = head.get("rel", "?")
            key = head.get("key", [])
            val = head.get("value")
            val_part = f"; {val}" if val is not None else ""
            lines.append(
                f"{prefix}- [#{nid}] RuleDerivation ({rule_name}): {rel}({key}{val_part})"
            )
            if depth >= max_depth:
                lines.append(f"{prefix}  - ... (max depth reached)")
                return
            for pid in node.get("premises", []):
                walk(str(pid), indent + 1, depth + 1)
            for nid_neg in node.get("negations", []):
                walk(str(nid_neg), indent + 1, depth + 1)
            for agg in node.get("aggregates", []):
                lines.append(
                    f"{prefix}  - AggSummary: {agg.get('op')} over {agg.get('rel')} "
                    f"(matched={agg.get('matched_count')}, result={agg.get('result')})"
                )
        elif ntype == "LatticeJoin":
            rel = node.get("rel", "?")
            key = node.get("key", [])
            val = node.get("value")
            lines.append(f"{prefix}- [#{nid}] LatticeJoin: {rel}({key}; {val})")
            if depth < max_depth:
                for inp in node.get("inputs", []):
                    walk(str(inp), indent + 1, depth + 1)
        elif ntype == "NegatedAbsence":
            rel = node.get("rel", "?")
            pat = node.get("key_pattern", [])
            reason = node.get("reason", "absent")
            lines.append(
                f"{prefix}- [#{nid}] NegatedAbsence: not {rel}({pat}) [{reason}]"
            )
        elif ntype == "Widened":
            rel = node.get("rel", "?")
            key = node.get("key", [])
            lines.append(
                f"{prefix}- [#{nid}] Widened: {rel}({key}) "
                f"{node.get('prev_value')} -> {node.get('widened_value')}"
            )
        elif ntype == "Narrowed":
            rel = node.get("rel", "?")
            key = node.get("key", [])
            lines.append(
                f"{prefix}- [#{nid}] Narrowed: {rel}({key}) "
                f"{node.get('prior_value')} -> {node.get('narrowed_value')} (step {node.get('step')})"
            )
        else:
            lines.append(f"{prefix}- [#{nid}] {ntype}: {json.dumps(node, ensure_ascii=False)}")

    walk(root_id, 0, 0)
    return "\n".join(lines)


def render_markdown_summary(report: dict[str, Any]) -> str:
    """Build a GitHub-Flavored Markdown report for `$GITHUB_STEP_SUMMARY`."""
    if not report.get("ok"):
        err = report.get("error", {})
        return "\n".join(
            [
                "## latticelog Dogfooding Self-Audit: ENGINE ERROR",
                "",
                "```text",
                err.get("diagnostic", str(err)),
                "```",
                "",
            ]
        )

    passed = bool(report.get("passed"))
    blocking = report.get("blocking", [])
    stats = report.get("stats", {})
    plan = report.get("plan", {})
    advisory = report.get("advisory", {})
    elapsed_ms = report.get("elapsed_ms", 0.0)
    ver = report.get("engine_version", "unknown")

    status_label = "PASS (0 blocking violations)" if passed else f"FAIL ({len(blocking)} blocking violation(s))"
    lines: list[str] = [
        f"## latticelog Dogfooding Self-Audit: {status_label}",
        "",
        f"> Powered by `wehhew/latticelog@{ver}` (`enable_provenance=true`, JS ESM via `load_json_str_rows`)",
        "",
        "### Engine RunStats",
        "",
        "| Metric | Value |",
        "| :--- | ---: |",
        f"| Strata evaluated / total | {stats.get('strata_evaluated', 0)} / {plan.get('strata', 0)} |",
        f"| Rules compiled | {plan.get('rules', 0)} |",
        f"| Iterations | {stats.get('iterations', 0)} |",
        f"| Total materialized facts | {stats.get('total_facts', 0)} |",
        f"| Proof nodes (`enable_provenance=true`) | {stats.get('proof_nodes', 0)} |",
        f"| Arena cells / Index entries | {stats.get('arena_cells', 0)} / {stats.get('index_entries', 0)} |",
        f"| Engine execution time | {elapsed_ms:.2f} ms |",
        "",
    ]

    if blocking:
        lines.extend(
            [
                "### Blocking Violations (with `explain()` Causal Proofs)",
                "",
                "| Group | Violation | Tuple |",
                "| :--- | :--- | :--- |",
            ]
        )
        for item in blocking:
            row_str = json.dumps(item.get("row", {}), ensure_ascii=False)
            lines.append(
                f"| `{item.get('group')}` | `{item.get('relation')}` | `{row_str}` |"
            )
        lines.append("")
        for idx, item in enumerate(blocking, start=1):
            rel = item.get("relation")
            row_str = json.dumps(item.get("row", {}), ensure_ascii=False)
            tree = format_proof_tree(item.get("proof"))
            lines.extend(
                [
                    f"<details>",
                    f"<summary>Proof #{idx}: <code>{rel}</code> {row_str}</summary>",
                    "",
                    "```text",
                    tree,
                    "```",
                    "</details>",
                    "",
                ]
            )
    else:
        lines.extend(
            [
                "### Blocking Invariants (9 / 9 Passed)",
                "",
                "- Package & Publish Purity: `ForbiddenProdDep`, `LatticePurityViolation`, `PublishManifestViolation` — **0 violations**",
                "- Kernel Layering & Cycles: `UnexpectedLayerViolation`, `UnexpectedFileCycle` — **0 violations**",
                "- Docs & `mooncakes.io` Links: `BrokenDocLink`, `OrphanDoc`, `BrokenPackageReadmeLink`, `BilingualDrift` — **0 violations**",
                "",
            ]
        )

    # Advisory 1: FileStats
    file_stats = sorted(
        advisory.get("file_stats", []),
        key=lambda r: (r.get("rank", 99), r.get("file", "")),
    )
    if file_stats:
        lines.extend(
            [
                "### Advisory: Kernel `FileStats` (`agg count` / `sum` / `max`)",
                "",
                "| Layer | File | Total Lines | Functions | Fn Lines | Max Fn Lines |",
                "| :---: | :--- | ---: | ---: | ---: | ---: |",
            ]
        )
        for r in file_stats:
            lines.append(
                f"| {r.get('rank')} | `{r.get('file')}` | {r.get('total_lines')} | "
                f"{r.get('fn_count')} | {r.get('fn_lines')} | {r.get('max_fn_lines')} |"
            )
        lines.append("")

    # Advisory 2: Top-10 FnFanOut
    fan_outs = sorted(
        advisory.get("fn_fan_out", []),
        key=lambda r: (-int(r.get("out_deg", 0)), r.get("fn_name", "")),
    )[:10]
    if fan_outs:
        lines.extend(
            [
                "### Advisory: Top-10 High Fan-Out Functions (`FnFanOut`)",
                "",
                "| Function | File | Callees (`out_deg`) |",
                "| :--- | :--- | ---: |",
            ]
        )
        for r in fan_outs:
            lines.append(
                f"| `{r.get('fn_name')}` | `{r.get('file')}` | {r.get('out_deg')} |"
            )
        lines.append("")

    # Advisory 3: PubCanAbort
    pub_abort = sorted(
        advisory.get("pub_can_abort", []),
        key=lambda r: (int(r.get("hops", 999)), r.get("file", ""), r.get("fn_name", "")),
    )
    if pub_abort:
        lines.extend(
            [
                f"### Advisory: Public Entrypoints Reaching Abort Guard (`PubCanAbort`: {len(pub_abort)} entries)",
                "",
                "| Public Function | File | Shortest Hops (`Min<Int>`) |",
                "| :--- | :--- | ---: |",
            ]
        )
        for r in pub_abort[:20]:
            lines.append(
                f"| `{r.get('fn_name')}` | `{r.get('file')}` | {r.get('hops')} |"
            )
        if len(pub_abort) > 20:
            lines.append(f"| ... ({len(pub_abort) - 20} more) | | |")
        lines.append("")

    # Advisory 4: DocDepth
    doc_depth = sorted(
        advisory.get("doc_depth", []),
        key=lambda r: (int(r.get("hops", 999)), r.get("path", "")),
    )
    if doc_depth:
        lines.extend(
            [
                "### Advisory: Documentation Shortest Click Depth (`DocDepth`, `Min<Int>`)",
                "",
                "| Page | Hops from Home |",
                "| :--- | ---: |",
            ]
        )
        for r in doc_depth:
            lines.append(f"| `{r.get('path')}` | {r.get('hops')} |")
        lines.append("")

    known_cycles = sorted(
        advisory.get("known_cycles", []),
        key=lambda r: (r.get("a", ""), r.get("b", "")),
    )
    if known_cycles:
        lines.extend(
            [
                "### Advisory: Whitelisted Core File Cycles (`FileMutualCycle`)",
                "",
                "| File A | File B | A→B Hops | B→A Hops |",
                "| :--- | :--- | ---: | ---: |",
            ]
        )
        for r in known_cycles:
            lines.append(
                f"| `{r.get('a')}` | `{r.get('b')}` | {r.get('ab_hops')} | {r.get('ba_hops')} |"
            )
        lines.append("")

    return "\n".join(lines)


def print_terminal_report(report: dict[str, Any]) -> None:
    if not report.get("ok"):
        err = report.get("error", {})
        print("[FAIL] latticelog self-audit engine error:", file=sys.stderr)
        print(err.get("diagnostic", str(err)), file=sys.stderr)
        return

    passed = bool(report.get("passed"))
    stats = report.get("stats", {})
    plan = report.get("plan", {})
    blocking = report.get("blocking", [])
    advisory = report.get("advisory", {})
    elapsed_ms = report.get("elapsed_ms", 0.0)
    ver = report.get("engine_version", "unknown")

    status = "PASS" if passed else "FAIL"
    print(
        f"[{status}] latticelog@{ver} self-audit "
        f"(blocking={len(blocking)}, facts={stats.get('total_facts', 0)}, "
        f"iters={stats.get('iterations', 0)}, strata={stats.get('strata_evaluated', 0)}/{plan.get('strata', 0)}, "
        f"proof_nodes={stats.get('proof_nodes', 0)}, time={elapsed_ms:.2f} ms)"
    )

    if blocking:
        print("\nBlocking violations (with explain() causal proofs):", file=sys.stderr)
        for idx, item in enumerate(blocking, start=1):
            print(
                f"\n  [{idx}] {item.get('group')} :: {item.get('relation')} {json.dumps(item.get('row', {}), ensure_ascii=False)}",
                file=sys.stderr,
            )
            print(format_proof_tree(item.get("proof")), file=sys.stderr)
    else:
        print(
            f"  Advisory summary: {len(advisory.get('file_stats', []))} kernel files, "
            f"{len(advisory.get('fn_fan_out', []))} calling fns, "
            f"{len(advisory.get('pub_can_abort', []))} pub->abort paths, "
            f"{len(advisory.get('doc_depth', []))} doc pages, "
            f"{len(advisory.get('known_cycles', []))} whitelisted core cycles."
        )


# ---------------------------------------------------------------------------
# 5. Zero-Dependency OASIS SARIF 2.1.0 Exporter (Stdlib Only)
# ---------------------------------------------------------------------------

SARIF_SCHEMA_URL = (
    "https://docs.oasis-open.org/sarif/sarif/v2.1.0/errata01/os/schemas/sarif-schema-2.1.0.json"
)

# Exact 22 standard OASIS SARIF 2.1.0 §3.38.8 `threadFlowLocation.kinds` values.
OASIS_210_THREAD_FLOW_KINDS: frozenset[str] = frozenset(
    {
        "acquire",
        "release",
        "enter",
        "exit",
        "call",
        "return",
        "branch",
        "implicit",
        "false",
        "true",
        "caution",
        "danger",
        "unknown",
        "unreachable",
        "taint",
        "function",
        "handler",
        "lock",
        "memory",
        "resource",
        "scope",
        "value",
    }
)

_SEMVER_20_RX = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)

_AUDIT_RULE_CATALOG: dict[str, dict[str, Any]] = {
    "ForbiddenProdDep": {
        "id": "LL-AUDIT-FORBIDDEN-PROD-DEP",
        "name": "ForbiddenProdDep",
        "short": "Forbidden non-core or blocked production dependency in datalog/",
        "full": "Production packages under datalog/ must maintain zero external dependencies and never import forbidden core packages (bigint, bench, quickcheck).",
        "level": "error",
        "tags": ["architecture", "supply-chain", "purity"],
    },
    "LatticePurityViolation": {
        "id": "LL-AUDIT-LATTICE-PURITY",
        "name": "LatticePurityViolation",
        "short": "datalog/lattice/ must never import root wehhew/latticelog",
        "full": "The datalog/lattice/ sub-package must stay strictly independent from root datalog/ engine modules.",
        "level": "error",
        "tags": ["architecture", "purity"],
    },
    "PublishManifestViolation": {
        "id": "LL-AUDIT-PUBLISH-MANIFEST",
        "name": "PublishManifestViolation",
        "short": "Forbidden file or build artifact in datalog/ publish manifest",
        "full": "Files listed by `moon -C datalog package --list` must not include build outputs, binaries, archives, secrets, or sibling directories.",
        "level": "error",
        "tags": ["packaging", "security"],
    },
    "UnexpectedLayerViolation": {
        "id": "LL-AUDIT-LAYER-VIOLATION",
        "name": "UnexpectedLayerViolation",
        "short": "Kernel datalog/*.mbt call crosses upward across FILE_LAYER_RANKS",
        "full": "A lower-ranked kernel file called a function in a strictly higher-ranked file without an explicit AllowedLayerException.",
        "level": "error",
        "tags": ["architecture", "layering"],
    },
    "UnexpectedFileCycle": {
        "id": "LL-AUDIT-FILE-CYCLE",
        "name": "UnexpectedFileCycle",
        "short": "Unwhitelisted mutual dependency cycle among datalog/*.mbt files",
        "full": "Two kernel files form a mutual call cycle outside AllowedFileCycle.",
        "level": "error",
        "tags": ["architecture", "cycles"],
    },
    "BrokenDocLink": {
        "id": "LL-AUDIT-BROKEN-DOC-LINK",
        "name": "BrokenDocLink",
        "short": "Broken relative Markdown link in documentation",
        "full": "A relative Markdown link resolves outside the repository or to a missing file.",
        "level": "error",
        "tags": ["documentation", "links"],
    },
    "OrphanDoc": {
        "id": "LL-AUDIT-ORPHAN-DOC",
        "name": "OrphanDoc",
        "short": "Documentation page unreachable from READMEs and mkdocs.yml nav",
        "full": "Every tracked documentation page must be reachable from README/README.zh-CN or mkdocs.yml nav.",
        "level": "error",
        "tags": ["documentation"],
    },
    "BrokenPackageReadmeLink": {
        "id": "LL-AUDIT-BROKEN-PKG-README-LINK",
        "name": "BrokenPackageReadmeLink",
        "short": "Package README relative link escapes datalog/ publish root",
        "full": "Relative links inside datalog/README.md or datalog/lattice/README.md break on mooncakes.io if they escape datalog/.",
        "level": "error",
        "tags": ["documentation", "packaging"],
    },
    "BilingualDrift": {
        "id": "LL-AUDIT-BILINGUAL-DRIFT",
        "name": "BilingualDrift",
        "short": "Missing EN/ZH counterpart documentation page",
        "full": "Every English documentation page must have a matching Chinese counterpart (and vice versa).",
        "level": "error",
        "tags": ["documentation", "i18n"],
    },
}


def _normalize_path_segments_to_uri(raw: str) -> str:
    cleaned = re.sub(r"^[A-Za-z]:", "", raw.strip().replace("\\", "/")).lstrip("/")
    if not cleaned:
        return ""
    stack: list[str] = []
    for seg in cleaned.split("/"):
        if seg == "" or seg == ".":
            continue
        if seg == "..":
            if stack:
                stack.pop()
            continue
        stack.append(_url_quote(seg, safe="-_.!~*'()"))
    return "/".join(stack)


def _normalize_artifact_uri(raw: str | None, fallback: str = "datalog/moon.mod") -> str:
    resolved = _normalize_path_segments_to_uri(str(raw or ""))
    if resolved:
        return resolved
    fb = _normalize_path_segments_to_uri(fallback)
    return fb if fb else "datalog/moon.mod"


def _compute_partial_fingerprint(parts: list[Any]) -> str:
    chunks: list[str] = [f"{len(parts)}:"]
    for p in parts:
        if p is None:
            chunks.append("n;")
        elif isinstance(p, bool):
            chunks.append("b1;" if p else "b0;")
        elif isinstance(p, (int, float)):
            s = str(p)
            chunks.append(f"d{len(s)}:{s}")
        else:
            s = str(p)
            chunks.append(f"s{len(s)}:{s}")
    return hashlib.sha256("".join(chunks).encode("utf-8")).hexdigest()


def _sanitize_sarif_kinds(kinds: list[str] | None) -> list[str] | None:
    if not kinds:
        return None
    out: list[str] = []
    seen: set[str] = set()
    for k in kinds:
        if k in OASIS_210_THREAD_FLOW_KINDS and k not in seen:
            seen.add(k)
            out.append(k)
    return out or None


def _is_strict_int(v: Any) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def _proof_node_deps(node: dict[str, Any]) -> list[int]:
    if not isinstance(node, dict):
        return []
    ntype = node.get("type")
    if ntype in ("EdbFact", "NegatedAbsence"):
        return []
    out: list[int] = []
    if ntype == "RuleDerivation":
        for field in ("premises", "negations"):
            vals = node.get(field)
            if isinstance(vals, list):
                for x in vals:
                    if _is_strict_int(x):
                        out.append(x)
        return out
    if ntype == "LatticeJoin":
        vals = node.get("inputs")
        if isinstance(vals, list):
            for x in vals:
                if _is_strict_int(x):
                    out.append(x)
        return out
    if ntype == "Widened":
        for field in ("prev_node", "trigger_node"):
            x = node.get(field)
            if _is_strict_int(x):
                out.append(x)
        return out
    if ntype == "Narrowed":
        for field in ("prior_node", "rhs_node"):
            x = node.get(field)
            if _is_strict_int(x):
                out.append(x)
        return out
    return []


def _format_proof_node_brief(nid: int, node: dict[str, Any]) -> str:
    if not isinstance(node, dict):
        return f"#{nid} [Unknown]"
    ntype = node.get("type", "Unknown")
    if ntype == "EdbFact":
        key = node.get("key")
        kstr = ", ".join(str(x) for x in key) if isinstance(key, list) else ""
        return f"#{nid} [EdbFact] {node.get('rel')}({kstr})"
    if ntype == "RuleDerivation":
        head = node.get("head") if isinstance(node.get("head"), dict) else {}
        hkey = head.get("key")
        kstr = ", ".join(str(x) for x in hkey) if isinstance(hkey, list) else ""
        rname = node.get("rule_name") or f"Rule #{node.get('rule_id', '?')}"
        return f"#{nid} [{rname}] {head.get('rel')}({kstr})"
    if ntype == "NegatedAbsence":
        kp = node.get("key_pattern")
        kstr = ", ".join(str(x) for x in kp) if isinstance(kp, list) else ""
        return f"#{nid} [NegatedAbsence] not {node.get('rel')}({kstr})"
    if ntype == "LatticeJoin":
        key = node.get("key")
        kstr = ", ".join(str(x) for x in key) if isinstance(key, list) else ""
        return f"#{nid} [LatticeJoin] {node.get('rel')}({kstr}; {node.get('value')})"
    return f"#{nid} [{ntype}] {node.get('rel', '')}"


def _resolve_proof_node_location(
    node: dict[str, Any],
    side_maps: dict[str, Any],
    fallback_uri: str,
    fallback_line: int | None,
) -> tuple[str, int | None, list[str] | None]:
    fn_def_lines: dict[str, tuple[str, int]] = side_maps.get("fn_def_lines", {})
    fn_call_lines: dict[tuple[str, str], tuple[str, int]] = side_maps.get("fn_call_lines", {})
    doc_link_lines: dict[tuple[str, str], int] = side_maps.get("doc_link_lines", {})
    pkg_dep_lines: dict[tuple[str, str, str], tuple[str, int]] = side_maps.get("pkg_dep_lines", {})

    ntype = node.get("type")
    if ntype == "EdbFact":
        rel = node.get("rel", "")
        key = node.get("key") if isinstance(node.get("key"), list) else []
        if rel == "FnCall" and len(key) >= 2:
            caller, callee = str(key[0]), str(key[1])
            loc = fn_call_lines.get((caller, callee)) or fn_def_lines.get(caller)
            if loc:
                return loc[0], loc[1], ["call"]
            return fallback_uri, fallback_line, ["call"]
        if rel == "FnDef" and len(key) >= 2:
            fn_name, fname = str(key[0]), str(key[1])
            loc = fn_def_lines.get(fn_name)
            if loc:
                return loc[0], loc[1], ["function"]
            return f"datalog/{fname}", 1, ["function"]
        if rel == "ProdFile" and len(key) >= 1:
            return f"datalog/{key[0]}", 1, ["acquire"]
        if rel == "DocLink" and len(key) >= 2:
            src, raw_t = str(key[0]), str(key[1])
            ln = doc_link_lines.get((src, raw_t))
            return src, ln or 1, ["acquire"]
        if rel in ("DocPage", "DocHome", "DocEntry", "PkgReadme") and len(key) >= 1:
            return str(key[0]), 1, ["acquire"]
        if rel == "PkgDep" and len(key) >= 3:
            src_pkg, dst_pkg, scope = str(key[0]), str(key[1]), str(key[2])
            loc = pkg_dep_lines.get((src_pkg, dst_pkg, scope))
            if loc:
                return loc[0], loc[1], ["acquire"]
            if src_pkg == "wehhew/latticelog/lattice":
                return "datalog/lattice/moon.pkg", 1, ["acquire"]
            return "datalog/moon.mod", 1, ["acquire"]
        if rel == "PublishFile" and len(key) >= 1:
            return "datalog/moon.mod", 1, ["acquire"]
        return fallback_uri, fallback_line, ["acquire"]

    if ntype == "NegatedAbsence":
        return fallback_uri, fallback_line, ["branch", "false"]

    if ntype == "RuleDerivation":
        head = node.get("head") if isinstance(node.get("head"), dict) else {}
        hrel = head.get("rel", "")
        hkey = head.get("key") if isinstance(head.get("key"), list) else []
        if hrel in ("FileDep", "FileDist", "UnexpectedLayerViolation", "FileMutualCycle", "UnexpectedFileCycle") and len(hkey) >= 1:
            return f"datalog/{hkey[0]}", 1, ["value"]
        if hrel in ("BrokenDocLink", "BrokenPackageReadmeLink") and len(hkey) >= 2:
            src, raw_t = str(hkey[0]), str(hkey[1])
            return src, doc_link_lines.get((src, raw_t), 1), ["value"]
        if hrel in ("OrphanDoc", "BilingualDrift") and len(hkey) >= 1:
            return str(hkey[0]), 1, ["value"]
        return fallback_uri, fallback_line, ["value"]

    if ntype == "Widened":
        return fallback_uri, fallback_line, ["caution", "value"]
    return fallback_uri, fallback_line, ["value"]


def _extract_dag_chains_bounded(
    dag: dict[str, Any], max_flows: int
) -> tuple[list[list[int]], bool]:
    nodes = dag.get("nodes")
    raw_root = dag.get("root")
    if not isinstance(nodes, dict) or not _is_strict_int(raw_root):
        return [], False
    root = int(raw_root)
    # Cons-cell step: (nid, leaf_deps_tuple, prev_step_or_None)
    memo: dict[int, tuple[list[tuple[int, tuple[int, ...], Any]], bool]] = {}
    in_stack: set[int] = set()

    def is_leaf(nid: int) -> bool:
        n = nodes.get(str(nid))
        return not isinstance(n, dict) or n.get("type") in ("EdbFact", "NegatedAbsence")

    # Explicit iterative post-order DFS stack: (nid, expanded, child_deps, leaf_deps_tuple)
    stack: list[tuple[int, bool, list[int], tuple[int, ...]]] = [(root, False, [], ())]

    while stack:
        nid, expanded, child_deps, leaf_deps = stack.pop()
        if not expanded:
            if nid in memo or nid in in_stack:
                continue
            node = nodes.get(str(nid))
            if not isinstance(node, dict):
                memo[nid] = ([(nid, (), None)], False)
                continue
            deps = _proof_node_deps(node)
            if not deps:
                memo[nid] = ([(nid, (), None)], False)
                continue

            if node.get("type") == "RuleDerivation":
                derived = [d for d in deps if not is_leaf(d)]
                leaves = tuple(d for d in deps if is_leaf(d))
                if not derived:
                    memo[nid] = ([(nid, leaves, None)], False)
                    continue
                in_stack.add(nid)
                stack.append((nid, True, derived, leaves))
                pushed: set[int] = set()
                for d in reversed(derived):
                    if d not in memo and d not in in_stack and d not in pushed:
                        pushed.add(d)
                        stack.append((d, False, [], ()))
            else:
                in_stack.add(nid)
                stack.append((nid, True, deps, ()))
                pushed = set()
                for d in reversed(deps):
                    if d not in memo and d not in in_stack and d not in pushed:
                        pushed.add(d)
                        stack.append((d, False, [], ()))
        else:
            in_stack.discard(nid)
            if nid in memo:
                continue
            out: list[tuple[int, tuple[int, ...], Any]] = []
            truncated = False
            for d in child_deps:
                if len(out) >= max_flows:
                    truncated = True
                    break
                sub_tails, sub_trunc = memo.get(d, ([(d, (), None)], False))
                if sub_trunc:
                    truncated = True
                for tail in sub_tails:
                    if len(out) >= max_flows:
                        truncated = True
                        break
                    out.append((nid, leaf_deps, tail))
            memo[nid] = (out if out else [(nid, leaf_deps, None)], truncated)

    root_tails, root_trunc = memo.get(root, ([(root, (), None)], False))
    materialized: list[list[int]] = []
    for tail in root_tails:
        steps: list[tuple[int, tuple[int, ...]]] = []
        cur: Any = tail
        while cur is not None:
            steps.append((cur[0], cur[1]))
            cur = cur[2]
        chain: list[int] = []
        for s_nid, s_leaves in reversed(steps):
            chain.extend(s_leaves)
            chain.append(s_nid)
        materialized.append(chain)
    return materialized, root_trunc


def _proof_dag_to_sarif_code_flows(
    dag: dict[str, Any] | None,
    side_maps: dict[str, Any],
    fallback_uri: str,
    fallback_line: int | None,
    *,
    max_hops: int = 32,
    max_flows: int = 4,
) -> list[dict[str, Any]]:
    if (
        not isinstance(dag, dict)
        or not _is_strict_int(dag.get("root"))
        or not isinstance(dag.get("nodes"), dict)
    ):
        return []
    nodes = dag["nodes"]
    root_id = int(dag["root"])
    if str(root_id) not in nodes:
        return []

    max_hops = max(1, int(max_hops))
    max_flows = max(1, int(max_flows))
    chains, truncated_flows = _extract_dag_chains_bounded(dag, min(max_flows * 2, max_flows + 8))

    thread_flows: list[dict[str, Any]] = []
    seen_keys: set[str] = set()
    any_hop_trunc = False

    for chain in chains:
        hops: list[dict[str, Any]] = []
        seen_ids: set[int] = set()
        for nid in chain:
            if nid in seen_ids:
                continue
            seen_ids.add(nid)
            node = nodes.get(str(nid))
            if not isinstance(node, dict):
                continue
            uri, lineno, raw_kinds = _resolve_proof_node_location(
                node, side_maps, fallback_uri, fallback_line
            )
            phys: dict[str, Any] = {
                "artifactLocation": {"uri": _normalize_artifact_uri(uri, fallback_uri)}
            }
            if _is_strict_int(lineno) and lineno >= 1:
                phys["region"] = {"startLine": lineno}
            loc_obj: dict[str, Any] = {
                "physicalLocation": phys,
                "message": {"text": _format_proof_node_brief(nid, node)},
            }
            hops.append({"location": loc_obj, "kinds": _sanitize_sarif_kinds(raw_kinds)})

        if not hops:
            continue

        total_steps = len(hops)
        truncated = total_steps > max_hops
        if truncated:
            if max_hops == 1:
                emitted = [hops[-1]]
            else:
                head = max_hops // 2
                tail = max_hops - head
                emitted = hops[:head] + hops[total_steps - tail :]
        else:
            emitted = hops

        tfls: list[dict[str, Any]] = []
        for idx, hop in enumerate(emitted):
            entry: dict[str, Any] = {
                "location": hop["location"],
                "executionOrder": idx + 1,
                "importance": "essential" if (idx == 0 or idx == len(emitted) - 1) else "important",
            }
            if hop["kinds"]:
                entry["kinds"] = hop["kinds"]
            tfls.append(entry)

        dkey = "\0".join(
            f"{t['location']['physicalLocation']['artifactLocation']['uri']}:"
            f"{t['location']['physicalLocation'].get('region', {}).get('startLine', 0)}:"
            f"{t['location']['message']['text']}"
            for t in tfls
        )
        if dkey in seen_keys:
            continue
        seen_keys.add(dkey)

        if len(thread_flows) >= max_flows:
            truncated_flows = True
            break

        if truncated:
            any_hop_trunc = True

        tf_obj: dict[str, Any] = {
            "id": f"flow-{len(thread_flows) + 1}",
            "locations": tfls,
        }
        if truncated:
            tf_obj["message"] = {
                "text": f"Derivation path truncated from {total_steps} steps to {len(emitted)} (maxHops={max_hops})."
            }
            tf_obj["properties"] = {
                "truncated": True,
                "totalSteps": total_steps,
                "emittedSteps": len(emitted),
                "maxHops": max_hops,
            }
        thread_flows.append(tf_obj)

    if not thread_flows:
        return []

    msg = f"Why-Provenance derivation for root proof node #{root_id}"
    notes: list[str] = []
    if any_hop_trunc:
        notes.append(f"hops truncated to maxHops={max_hops}")
    if truncated_flows:
        notes.append(f"flows truncated to maxFlows={max_flows}")
    if notes:
        msg = f"{msg} ({'; '.join(notes)})"

    cf: dict[str, Any] = {"message": {"text": msg}, "threadFlows": thread_flows}
    if any_hop_trunc or truncated_flows:
        props: dict[str, Any] = {}
        if any_hop_trunc:
            props["truncatedHops"] = True
            props["maxHops"] = max_hops
        if truncated_flows:
            props["truncatedFlows"] = True
            props["maxFlows"] = max_flows
        cf["properties"] = props
    return [cf]


def _resolve_blocking_primary_location(
    item: dict[str, Any], side_maps: dict[str, Any]
) -> tuple[str, int | None]:
    rel = str(item.get("relation", ""))
    row = item.get("row", {})
    dag = item.get("proof")
    fn_def_lines: dict[str, tuple[str, int]] = side_maps.get("fn_def_lines", {})
    fn_call_lines: dict[tuple[str, str], tuple[str, int]] = side_maps.get("fn_call_lines", {})
    doc_link_lines: dict[tuple[str, str], int] = side_maps.get("doc_link_lines", {})
    pkg_dep_lines: dict[tuple[str, str, str], tuple[str, int]] = side_maps.get("pkg_dep_lines", {})

    if rel == "ForbiddenProdDep":
        src = str(row.get("src", ""))
        dst = str(row.get("dst", ""))
        loc = pkg_dep_lines.get((src, dst, "prod"))
        if loc:
            return loc
        return ("datalog/lattice/moon.pkg" if src == "wehhew/latticelog/lattice" else "datalog/moon.mod"), 1

    if rel == "LatticePurityViolation":
        dst = str(row.get("dst", ""))
        loc = pkg_dep_lines.get(("wehhew/latticelog/lattice", dst, "prod"))
        return loc if loc else ("datalog/lattice/moon.pkg", 1)

    if rel == "PublishManifestViolation":
        return "datalog/moon.mod", 1

    if rel in ("UnexpectedLayerViolation", "UnexpectedFileCycle"):
        target_file = str(row.get("src") if rel == "UnexpectedLayerViolation" else row.get("a", ""))
        target_uri = f"datalog/{target_file}" if target_file else "datalog/moon.mod"
        # Scan proof DAG EdbFact("FnCall", [caller, callee]) to pinpoint exact offending call/fn line
        if isinstance(dag, dict) and isinstance(dag.get("nodes"), dict):
            for node in dag["nodes"].values():
                if (
                    isinstance(node, dict)
                    and node.get("type") == "EdbFact"
                    and node.get("rel") == "FnCall"
                    and isinstance(node.get("key"), list)
                    and len(node["key"]) >= 2
                ):
                    caller, callee = str(node["key"][0]), str(node["key"][1])
                    loc = fn_call_lines.get((caller, callee)) or fn_def_lines.get(caller)
                    if loc and loc[0] == target_uri:
                        return loc
        return target_uri, 1

    if rel in ("BrokenDocLink", "BrokenPackageReadmeLink"):
        src = str(row.get("src", "README.md"))
        raw_t = str(row.get("raw_target", ""))
        return src, doc_link_lines.get((src, raw_t), 1)

    if rel in ("OrphanDoc", "BilingualDrift"):
        return str(row.get("path", "README.md")), 1

    return "tools/ci_audit/audit.mbt", 1


def build_sarif_report(
    report: dict[str, Any],
    side_maps: dict[str, Any] | None = None,
    *,
    max_hops: int = 32,
    max_flows: int = 4,
    include_raw_proof_dag: bool = False,
) -> dict[str, Any]:
    """Convert a `run_ci_audit` JSON report into an OASIS SARIF 2.1.0 log (stdlib only)."""
    smaps = side_maps or {}
    rules: list[dict[str, Any]] = []
    rule_idx_by_id: dict[str, int] = {}
    results: list[dict[str, Any]] = []

    def ensure_rule(rel_name: str) -> tuple[str, int, str]:
        meta = _AUDIT_RULE_CATALOG.get(
            rel_name,
            {
                "id": f"LL-AUDIT-{rel_name.upper()}",
                "name": rel_name,
                "short": f"CI self-audit violation in {rel_name}",
                "full": f"Blocking violation derived in {rel_name}.",
                "level": "error",
                "tags": ["audit"],
            },
        )
        rid = meta["id"]
        if rid not in rule_idx_by_id:
            rule_idx_by_id[rid] = len(rules)
            rules.append(
                {
                    "id": rid,
                    "name": meta["name"],
                    "shortDescription": {"text": meta["short"]},
                    "fullDescription": {"text": meta["full"]},
                    "defaultConfiguration": {"level": meta["level"]},
                    "properties": {"tags": list(meta["tags"])},
                }
            )
        return rid, rule_idx_by_id[rid], meta["level"]

    if not report.get("ok"):
        err = report.get("error", {})
        diag = str(err.get("diagnostic", err))
        rid, ridx, lvl = ensure_rule("EngineError")
        results.append(
            {
                "ruleId": rid,
                "ruleIndex": ridx,
                "level": lvl,
                "message": {"text": f"latticelog CI self-audit engine error: {diag}"},
                "locations": [
                    {
                        "physicalLocation": {
                            "artifactLocation": {"uri": "tools/ci_audit/audit.mbt"},
                            "region": {"startLine": 1},
                        }
                    }
                ],
                "partialFingerprints": {
                    "primaryLocationLineHash": _compute_partial_fingerprint([rid, diag])
                },
            }
        )
    else:
        for item in report.get("blocking", []):
            rel = str(item.get("relation", "UnknownViolation"))
            group = str(item.get("group", "audit"))
            row = item.get("row", {})
            proof = item.get("proof")
            rid, ridx, lvl = ensure_rule(rel)
            uri_raw, lineno = _resolve_blocking_primary_location(item, smaps)
            uri = _normalize_artifact_uri(uri_raw)

            phys: dict[str, Any] = {"artifactLocation": {"uri": uri}}
            if _is_strict_int(lineno) and lineno >= 1:
                phys["region"] = {"startLine": lineno}

            row_canon = json.dumps(row, sort_keys=True, ensure_ascii=False)
            msg = f"[{group}] {rel}: {row_canon}"
            fp = _compute_partial_fingerprint([rid, uri, lineno or 0, row_canon])

            code_flows = _proof_dag_to_sarif_code_flows(
                proof,
                smaps,
                uri_raw,
                lineno,
                max_hops=max_hops,
                max_flows=max_flows,
            )

            props: dict[str, Any] = {"group": group, "relation": rel, "row": row}
            if include_raw_proof_dag and isinstance(proof, dict):
                props["proofDag"] = proof

            res_obj: dict[str, Any] = {
                "ruleId": rid,
                "ruleIndex": ridx,
                "level": lvl,
                "message": {"text": msg},
                "locations": [{"physicalLocation": phys}],
                "partialFingerprints": {"primaryLocationLineHash": fp},
                "properties": props,
            }
            if code_flows:
                res_obj["codeFlows"] = code_flows
            results.append(res_obj)

    ver = str(report.get("engine_version", "0.3.0"))
    driver: dict[str, Any] = {
        "name": "latticelog-ci-self-audit",
        "fullName": "latticelog Dogfooding CI Self-Audit",
        "informationUri": "https://wehhew.github.io/latticelog/",
        "rules": rules,
    }
    if _SEMVER_20_RX.match(ver):
        driver["semanticVersion"] = ver
    else:
        driver["version"] = ver

    return {
        "$schema": SARIF_SCHEMA_URL,
        "version": "2.1.0",
        "runs": [
            {
                "tool": {"driver": driver},
                "results": results,
            }
        ],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Run latticelog dogfooding CI self-audit."
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=REPO_ROOT,
        help="Repository root directory.",
    )
    parser.add_argument(
        "--module",
        type=Path,
        default=DEFAULT_MODULE,
        help="Compiled tools/ci_audit JS ESM path.",
    )
    parser.add_argument(
        "--runner",
        type=Path,
        default=DEFAULT_RUNNER,
        help="Node ESM runner script path.",
    )
    parser.add_argument(
        "--summary-out",
        type=Path,
        default=None,
        help="Optional path to write Markdown summary (defaults to $GITHUB_STEP_SUMMARY if set).",
    )
    parser.add_argument(
        "--dump-facts",
        type=Path,
        default=None,
        help="Optional path to dump extracted facts JSON for debugging.",
    )
    parser.add_argument(
        "--sarif",
        type=Path,
        default=None,
        help="Optional path to write OASIS SARIF 2.1.0 JSON report (GitHub Code Scanning compatible).",
    )
    parser.add_argument(
        "--include-raw-proof-dag",
        action="store_true",
        help="Opt-in: embed raw Proof DAG JSON in SARIF result.properties.proofDag (default: false).",
    )
    args = parser.parse_args(argv)

    if extract_all_facts is _DEFAULT_EXTRACT_ALL_FACTS:
        facts, side_maps = extract_all_facts_with_locations(args.repo_root)
    else:
        facts = extract_all_facts(args.repo_root)
        side_maps = {}

    if args.dump_facts is not None:
        args.dump_facts.write_text(
            json.dumps(facts, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
            newline="\n",
        )

    report = execute_audit_facts(
        facts, runner_path=args.runner, module_path=args.module
    )
    print_terminal_report(report)

    if args.sarif is not None:
        sarif_log = build_sarif_report(
            report,
            side_maps,
            include_raw_proof_dag=args.include_raw_proof_dag,
        )
        args.sarif.parent.mkdir(parents=True, exist_ok=True)
        args.sarif.write_text(
            json.dumps(sarif_log, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
            newline="\n",
        )

    summary_md = render_markdown_summary(report)
    summary_target = args.summary_out
    if summary_target is None:
        gh_summary = os.environ.get("GITHUB_STEP_SUMMARY", "").strip()
        if gh_summary:
            summary_target = Path(gh_summary)

    if summary_target is not None:
        summary_target.parent.mkdir(parents=True, exist_ok=True)
        with summary_target.open("a", encoding="utf-8", newline="\n") as fh:
            fh.write(summary_md)
            if not summary_md.endswith("\n"):
                fh.write("\n")

    return 0 if (report.get("ok") and report.get("passed")) else 1


if __name__ == "__main__":
    raise SystemExit(main())
