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
import json
import os
import posixpath
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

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


def parse_moon_mod_imports(text: str) -> list[str]:
    """Extract module names from `import { ... }` blocks in `moon.mod`."""
    cleaned = _strip_line_comments(text)
    deps: list[str] = []
    for match in _IMPORT_BLOCK_RX.finditer(cleaned):
        body = match.group(1)
        for line in body.splitlines():
            m = _QUOTED_STR_RX.search(line)
            if not m:
                continue
            raw = m.group(1).strip()
            mod_name = raw.split("@", 1)[0].strip()
            if mod_name:
                deps.append(mod_name)
    return deps


def parse_moon_pkg_imports(text: str) -> list[tuple[str, str]]:
    """Extract `(pkg_path, scope)` pairs from `moon.pkg` (`prod` vs `wbtest`/`test`)."""
    cleaned = _strip_line_comments(text)
    out: list[tuple[str, str]] = []
    for match in _IMPORT_BLOCK_RX.finditer(cleaned):
        body = match.group(1)
        scope = (match.group(2) or "prod").strip()
        for line in body.splitlines():
            m = _QUOTED_STR_RX.search(line)
            if not m:
                continue
            pkg = m.group(1).strip()
            if pkg:
                out.append((pkg, scope))
    return out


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


def extract_pkg_facts(
    repo_root: Path,
    *,
    publish_files: list[str] | None = None,
) -> dict[str, list[dict[str, Any]]]:
    """Extract `ProdPkg`, `PkgDep`, and `PublishFile` facts from `datalog/`."""
    datalog_dir = repo_root / "datalog"
    root_mod = _read_moon_mod_name(datalog_dir / "moon.mod")

    prod_pkgs: set[str] = set()
    pkg_deps: set[tuple[str, str, str]] = set()

    # Module-level imports from datalog/moon.mod (should be empty for zero-dep core)
    mod_imports = parse_moon_mod_imports(
        (datalog_dir / "moon.mod").read_text(encoding="utf-8")
    )
    for dep in mod_imports:
        pkg_deps.add((root_mod, dep, "prod"))

    # Package-level imports from datalog/**/moon.pkg
    for pkg_file in sorted(datalog_dir.rglob("moon.pkg")):
        rel_dir = pkg_file.parent.relative_to(datalog_dir).as_posix()
        if "_build" in rel_dir.split("/") or ".mooncakes" in rel_dir.split("/"):
            continue
        pkg_name = root_mod if rel_dir == "." else f"{root_mod}/{rel_dir}"
        prod_pkgs.add(pkg_name)
        for dep, scope in parse_moon_pkg_imports(pkg_file.read_text(encoding="utf-8")):
            pkg_deps.add((pkg_name, dep, scope))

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

    return {
        "ProdPkg": [{"pkg": p} for p in sorted(prod_pkgs)],
        "PkgDep": [
            {"src": s, "dst": d, "scope": sc}
            for (s, d, sc) in sorted(pkg_deps)
        ],
        "PublishFile": [{"path": p} for p in sorted(set(publish_files))],
    }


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


def extract_mbt_facts(
    datalog_dir: Path,
    *,
    layer_ranks: dict[str, int] | None = None,
) -> dict[str, list[dict[str, Any]]]:
    """Extract `ProdFile`, `FnDef`, `FnCall`, and `AbortGuard` from `datalog/*.mbt`."""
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

    # Pass 1: collect all function definitions
    fn_records: list[tuple[str, str, str, str | None, bool, int, str, str]] = []
    by_qual: dict[str, str] = {}
    by_free: dict[str, tuple[str, str]] = {}
    by_method: dict[str, list[tuple[str, str, str]]] = {}

    for fname, clean in clean_sources.items():
        matches = list(_FN_HDR_RX.finditer(clean))
        for idx, m in enumerate(matches):
            is_pub = m.group(1) is not None
            ty = m.group(2)
            short_name = m.group(3)
            qual = f"{ty}::{short_name}" if ty else short_name
            next_start = matches[idx + 1].start() if idx + 1 < len(matches) else len(clean)
            chunk = clean[m.start() : next_start]
            brace_idx = chunk.find("{")
            if brace_idx != -1:
                end_brace = _find_matching_brace(chunk, brace_idx)
                sig_text = chunk[:brace_idx]
                body_text = chunk[brace_idx : end_brace + 1]
                fn_lines = chunk[: end_brace + 1].count("\n") + 1
            else:
                sig_text = chunk
                body_text = ""
                fn_lines = 1
            fn_records.append(
                (fname, qual, short_name, ty, is_pub, fn_lines, sig_text, body_text)
            )
            by_qual[qual] = fname
            if ty is None:
                by_free[short_name] = (fname, qual)
            else:
                by_method.setdefault(short_name, []).append((fname, qual, ty))

    # Pass 2: resolve calls inside each function body
    fn_calls: set[tuple[str, str]] = set()
    for _fname, src_qual, _short, src_ty, _is_pub, _lines, sig_text, body_text in fn_records:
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
                fn_calls.add((src_qual, target))

        # 2b. Receiver method calls: recv.method(...) or recv.field.method(...)
        for dm in _DOT_CALL_RX.finditer(body_text):
            recv = dm.group(1)
            mid_field = dm.group(2)
            meth = dm.group(3)
            cands = by_method.get(meth)
            if not cands:
                continue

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
                    fn_calls.add((src_qual, qual_target))
                    continue

            if meth in STDLIB_METHODS:
                continue

            if len(cands) == 1:
                fn_calls.add((src_qual, cands[0][1]))

        # 2c. Free function calls: name(...)
        for fm in _FREE_CALL_RX.finditer(body_text):
            nm = fm.group(1)
            if nm in by_free:
                fn_calls.add((src_qual, by_free[nm][1]))

    fn_def_rows = [
        {
            "fn_name": qual,
            "file": fname,
            "is_pub": is_pub,
            "fn_lines": fn_lines,
        }
        for (fname, qual, _short, _ty, is_pub, fn_lines, _sig, _body) in fn_records
    ]
    abort_guard_rows = [
        {"fn_name": g} for g in _ABORT_GUARD_NAMES if g in by_qual
    ]

    return {
        "ProdFile": prod_file_rows,
        "FnDef": fn_def_rows,
        "FnCall": [{"caller": c, "callee": t} for (c, t) in sorted(fn_calls)],
        "AbortGuard": abort_guard_rows,
    }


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


def extract_markdown_relative_links(md_text: str) -> list[tuple[str, str]]:
    """Extract `(raw_target, clean_rel_path)` relative links outside code blocks/spans."""
    links: list[tuple[str, str]] = []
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
                continue
            non_fenced_lines.append(_strip_inline_code(line))
        else:
            if stripped.startswith(fence_char * fence_len) and stripped.strip(fence_char).strip() == "":
                in_fence = False
            continue

    def _handle_target(raw_spec: str) -> None:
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
        links.append((raw, clean))

    cleaned_body = "\n".join(non_fenced_lines)
    for m in _MD_LINK_RX.finditer(cleaned_body):
        _handle_target(m.group(1))
    for m in _MD_REF_DEF_RX.finditer(cleaned_body):
        _handle_target(m.group(2))
    return links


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


def extract_doc_facts(repo_root: Path) -> dict[str, list[dict[str, Any]]]:
    """Extract `DocPage`, `DocHome`, `DocEntry`, `DocLink`, and `PkgReadme`."""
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
    for rel in sorted(set(candidates)):
        cls = classify_doc_page(rel)
        if cls is None:
            continue
        lang, slug = cls
        doc_pages.append({"path": rel, "lang": lang, "slug": slug})

        text = (repo_root / rel).read_text(encoding="utf-8")
        src_dir = posixpath.dirname(rel)
        for raw_target, clean_rel in extract_markdown_relative_links(text):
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

    return {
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


def extract_all_facts(
    repo_root: Path,
    *,
    publish_files: list[str] | None = None,
) -> dict[str, list[dict[str, Any]]]:
    """Extract all 12 structured JSON fact tables for `tools/ci_audit`."""
    facts: dict[str, list[dict[str, Any]]] = {}
    facts.update(extract_pkg_facts(repo_root, publish_files=publish_files))
    facts.update(extract_mbt_facts(repo_root / "datalog"))
    facts.update(extract_doc_facts(repo_root))
    return facts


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
    args = parser.parse_args(argv)

    facts = extract_all_facts(args.repo_root)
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
