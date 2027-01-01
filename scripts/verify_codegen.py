#!/usr/bin/env python3
"""Live `moon check --deny-warn --target wasm-gc` verification gate for `tools/codegen`.

Generates MoonBit `FromRow` bindings via `wehhew/latticelog_codegen` for:
  1. All 4 `tools/analysis_kit` templates (`taint`, `const_prop`, `interval_bounds`, `resource_lifecycle`)
  2. `tools/ci_audit/audit.mbt` (`AUDIT_RULES_DSL`)
  3. `playground/bridge.mbt` (`AUDIT_RULES_DSL`) and all 5 `playground/web/samples.js` presets
  4. All 5 `bindings/js/templates/*` DSLs (`01-sbom`, `02-rbac`, `03-agent-guard`, `04-ts-arch`, `04-ts-taint`)
  5. An SBOM `ref`-column DSL (matching `mcp_sbom_audit`) and a torture DSL containing:
     - All 112 legal Datalog column identifiers corresponding to MoonBit 1.0 keywords & live `moonc v1.0.0-rc3` `[0035]` reserved words (plus `_` in `ALL_MOONBIT_KEYWORDS`, 113 total)
     - Intra-relation collisions (`var`/`Var`/`var_`/`var__2`, `ref`/`ref_`, `engine`/`eng_`, `EdgeCols`)
     - Cross-relation collisions (`FooBar`/`foo_bar`, `_foo`/`_Foo`/`__foo`/`Foo`/`foo`, `A_B`/`AB`, `var`/`var_`, `Flag`/`flag`, `Dup`/`dup`/`dup_2`)

Every emitted `.mbt` module is written into an isolated temporary MoonBit package with
strict compiler warning flags and checked live with `moon check --deny-warn --target <target>`,
with compiled `.mi` artifact verification per generated package.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = Path(__file__).resolve().parents[1]

# Complete 113 MoonBit 1.0 keywords & reserved words:
#   39 originally escaped
# + 19 hard parse errors in moonc v1.0.0-rc3
# + 30 `[0035]` reserved words listed in issue #91
# + 24 additional live moonc v1.0.0-rc3 `[0035]` reserved words
# + 1 defensive wildcard token (`_`)
ALL_MOONBIT_KEYWORDS: tuple[str, ...] = (
    # 39 originally escaped
    "as", "async", "break", "catch", "const", "continue", "derive", "else", "enum",
    "extern", "false", "fn", "for", "guard", "if", "impl", "in", "is", "let", "loop",
    "match", "module", "mut", "noraise", "priv", "pub", "raise", "return", "struct",
    "suberror", "test", "trait", "true", "try", "type", "typealias", "using", "while", "with",
    # 19 hard parse errors in moonc v1.0.0-rc3
    "and", "declare", "defer", "enumview", "errdefer", "extend", "extenum", "import",
    "letrec", "lexmatch", "lexscan", "nobreak", "nocancel", "proof_assert", "proof_let",
    "readonly", "throw", "var", "where",
    # 30 [0035] reserved-word warnings listed in issue #91
    "abstract", "alias", "assert", "await", "comptime", "do", "dyn", "export", "final",
    "local", "macro", "method", "move", "namespace", "override", "package", "protected",
    "recur", "ref", "resume", "sealed", "static", "super", "typeof", "unsafe", "use",
    "virtual", "void", "volatile", "yield",
    # 24 additional live moonc v1.0.0-rc3 [0035] reserved-word warnings
    "anyframe", "anytype", "asm", "assume", "atomic", "constructor", "define", "downcast",
    "dynclass", "dynobj", "dynrec", "finally", "include", "inherit", "isnot", "lazy",
    "member", "mixin", "noasync", "opaque", "orelse", "threadlocal", "unreachable", "upcast",
    # 1 defensive wildcard token
    "_",
)

# 4 MoonBit keywords that are also Datalog lexer keywords; use TitleCase in Datalog so
# `sanitize_field_ident` converts them via `to_snake_case` back to the exact keyword before escaping.
_DATALOG_LEXER_KEYWORDS = frozenset({"false", "in", "let", "true"})
_MODULE_NAME_RE = re.compile(r"^[a-z][a-z0-9_]*$")

STRICT_WARNINGS = (
    "+test_unqualified_package+unqualified_local_using+missing_doc"
    "+unnecessary_view_op+unnecessary_annotation+implicit_impl_as_method"
)


def _moon_bin() -> str:
    return shutil.which("moon") or "moon"


def _clean_moon_env() -> dict[str, str]:
    """Returns a subprocess environment isolated from outer workspace overrides."""
    env = os.environ.copy()
    for var in ("MOON_WORK", "MOON_NO_WORKSPACE", "MOON_BUILD_DIR", "MOON_MOD"):
        env.pop(var, None)
    return env


def _read_datalog_version(repo_root: Path) -> str:
    text = (repo_root / "datalog" / "moon.mod").read_text(encoding="utf-8")
    m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.MULTILINE)
    if not m:
        raise RuntimeError("Failed to read version from datalog/moon.mod")
    return m.group(1)


def _scan_js_template_literal(text: str, open_backtick: int) -> tuple[str, int]:
    """Scans a JS template literal starting at `open_backtick`, decoding escapes accurately."""
    if open_backtick < 0 or open_backtick >= len(text) or text[open_backtick] != "`":
        raise RuntimeError(f"Expected opening backtick at offset {open_backtick}")
    out: list[str] = []
    i = open_backtick + 1
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "\\":
            if i + 1 >= n:
                raise RuntimeError("Unterminated escape in JS template literal")
            nxt = text[i + 1]
            if nxt == "\r" and i + 2 < n and text[i + 2] == "\n":
                i += 3
            elif nxt in ("\n", "\r"):
                i += 2
            elif nxt == "n":
                out.append("\n")
                i += 2
            elif nxt == "r":
                out.append("\r")
                i += 2
            elif nxt == "t":
                out.append("\t")
                i += 2
            else:
                out.append(nxt)
                i += 2
            continue
        if ch == "`":
            return "".join(out), i + 1
        if ch == "$" and i + 1 < n and text[i + 1] == "{":
            raise RuntimeError("Unsupported unescaped `${...}` interpolation in JS template literal")
        out.append(ch)
        i += 1
    raise RuntimeError("Unterminated JS template literal")


def _scan_js_quoted(text: str, start: int) -> int:
    quote = text[start]
    i = start + 1
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "\\":
            i += 2
            continue
        if ch == quote:
            return i + 1
        i += 1
    raise RuntimeError(f"Unterminated JS string starting at offset {start}")


def _extract_mbt_multiline_const(path: Path, const_name: str) -> str:
    text = path.read_text(encoding="utf-8")
    pattern = re.compile(
        rf"const\s+{re.escape(const_name)}\s*:\s*String\s*=\s*\n((?:\s*#\|[^\n]*\n)+)",
        re.MULTILINE,
    )
    m = pattern.search(text)
    if not m:
        raise RuntimeError(f"Failed to extract `{const_name}` from {path}")
    lines = []
    for raw_line in re.split(r"\r\n|\n|\r", m.group(1)):
        idx = raw_line.find("#|")
        if idx >= 0:
            lines.append(raw_line[idx + 2 :])
    dsl = "\n".join(lines).strip()
    if "rel " not in dsl and "lat " not in dsl:
        raise RuntimeError(f"Extracted `{const_name}` from {path} looks empty/invalid")
    return dsl


def _extract_js_template_const(path: Path, const_name: str) -> str:
    text = path.read_text(encoding="utf-8")
    pattern = re.compile(rf"export\s+const\s+{re.escape(const_name)}\s*=\s*`")
    m = pattern.search(text)
    if not m:
        raise RuntimeError(f"Failed to extract `{const_name}` from {path}")
    raw, _ = _scan_js_template_literal(text, m.end() - 1)
    dsl = raw.strip()
    if "rel " not in dsl and "lat " not in dsl:
        raise RuntimeError(f"Extracted `{const_name}` from {path} looks empty/invalid")
    return dsl


def _extract_playground_presets(path: Path) -> list[tuple[str, str]]:
    text = path.read_text(encoding="utf-8")
    m = re.search(r"export\s+const\s+PLAYGROUND_PRESETS\s*=\s*([{\[])", text)
    if not m:
        raise RuntimeError(f"Failed to locate PLAYGROUND_PRESETS literal in {path}")
    open_ch = m.group(1)
    close_ch = "}" if open_ch == "{" else "]"
    i = m.end() - 1
    n = len(text)
    depth = 0
    presets: list[tuple[str, str]] = []
    while i < n:
        ch = text[i]
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            nl = text.find("\n", i + 2)
            i = n if nl < 0 else nl + 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            end_c = text.find("*/", i + 2)
            if end_c < 0:
                raise RuntimeError(f"Unterminated block comment in {path}")
            i = end_c + 2
            continue
        if ch in ("'", '"'):
            i = _scan_js_quoted(text, i)
            continue
        if ch == "`":
            _, i = _scan_js_template_literal(text, i)
            continue
        if ch == open_ch:
            depth += 1
            i += 1
            continue
        if ch == close_ch:
            depth -= 1
            i += 1
            if depth == 0:
                break
            continue
        # Match `dsl: `...`` key inside PLAYGROUND_PRESETS object entries
        if ch == "d" and text.startswith("dsl", i) and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] == "_")):
            km = re.match(r"dsl\s*:\s*`", text[i:])
            if km:
                raw, next_i = _scan_js_template_literal(text, i + km.end() - 1)
                dsl = raw.strip()
                if "rel " not in dsl and "lat " not in dsl:
                    raise RuntimeError(f"Preset #{len(presets) + 1} in {path} looks empty/invalid")
                presets.append((f"playground_preset_{len(presets) + 1}", dsl))
                i = next_i
                continue
        i += 1
    if depth != 0:
        raise RuntimeError(f"Unterminated PLAYGROUND_PRESETS literal in {path}")
    if len(presets) < 5:
        raise RuntimeError(f"Expected >= 5 presets in {path}, found {len(presets)}")
    return presets


def build_torture_dsl() -> str:
    """Builds a torture DSL covering all 112 legal MoonBit keyword columns and intra/cross-relation collisions."""
    assert len(ALL_MOONBIT_KEYWORDS) == 113
    assert len(set(ALL_MOONBIT_KEYWORDS)) == 113
    ident_keywords = [kw for kw in ALL_MOONBIT_KEYWORDS if kw != "_"]
    assert len(ident_keywords) == 112
    lines: list[str] = []
    # Split 112 keyword columns across 4 relations of 28 columns each
    chunk_size = 28
    for chunk_idx in range(0, len(ident_keywords), chunk_size):
        chunk = ident_keywords[chunk_idx : chunk_idx + chunk_size]
        cols = []
        for kw in chunk:
            col_name = kw.capitalize() if kw in _DATALOG_LEXER_KEYWORDS else kw
            cols.append(f"{col_name}: Str")
        lines.append(f"rel KwBatch{chunk_idx // chunk_size + 1}({', '.join(cols)}).")

    # Intra-relation keyword/escaping/engine-param/edge-column collisions
    lines.extend([
        "rel IntraDup(var: Str, Var: Str, var_: Int, var__2: Bool, ref: Str, ref_: Int, member: Str, member_: Int, engine: Str, eng_: Str).",
        "rel EdgeCols(_x: Int, __x: Str, rv: Bool, init: Str, main: Str).",
        "lat IntraLat(alias: Str; method: Max<Int>).",
        # Cross-relation PascalCase & snake_case collisions
        "rel FooBar(x: Int).",
        "rel foo_bar(x: Str).",
        "rel _foo(x: Int).",
        "rel _Foo(x: Str).",
        "rel __foo(x: Bool).",
        "rel Foo(x: Bool).",
        "rel foo(x: Float).",
        "rel A_B(x: Int).",
        "rel AB(x: Str).",
        "rel var(ref: Str, alias: Int).",
        "rel var_(method: Str).",
        "rel member(include: Str, define: Int).",
        "rel Flag().",
        "rel flag().",
        "rel Dup(x: Int).",
        "rel dup(x: Str).",
        "rel dup_2(x: Bool).",
        # SBOM-style `ref` column matching mcp_sbom_audit
        "rel Component(ref: Str, name: Str, version: Str).",
        "lat Risk(ref: Str; score: Max<Int>).",
        "Risk(r; 10) :- Component(r, _, _).",
    ])
    return "\n".join(lines)


def collect_ecosystem_dsls(repo_root: Path) -> list[tuple[str, str]]:
    """Collects all live ecosystem DSLs (besides analysis_kit, which is imported directly in MoonBit)."""
    dsls: list[tuple[str, str]] = [
        ("ci_audit", _extract_mbt_multiline_const(repo_root / "tools" / "ci_audit" / "audit.mbt", "AUDIT_RULES_DSL")),
        ("playground_bridge", _extract_mbt_multiline_const(repo_root / "playground" / "bridge.mbt", "AUDIT_RULES_DSL")),
        ("tpl_01_sbom", _extract_js_template_const(repo_root / "bindings" / "js" / "templates" / "01-github-action-sbom" / "index.mjs", "SBOM_GATE_DSL")),
        ("tpl_02_rbac", _extract_js_template_const(repo_root / "bindings" / "js" / "templates" / "02-edge-rbac-middleware" / "index.mjs", "EDGE_RBAC_DSL")),
        ("tpl_03_guard", _extract_js_template_const(repo_root / "bindings" / "js" / "templates" / "03-agent-tool-guard" / "index.mjs", "AGENT_TOOL_GUARD_DSL")),
        ("tpl_04_ts_arch", _extract_js_template_const(repo_root / "bindings" / "js" / "templates" / "04-ts-code-audit" / "tier_a_arch.mjs", "TS_ARCH_AUDIT_DSL")),
        ("tpl_04_ts_taint", _extract_js_template_const(repo_root / "bindings" / "js" / "templates" / "04-ts-code-audit" / "tier_b_taint.mjs", "TS_TAINT_AUDIT_DSL")),
    ]
    dsls.extend(_extract_playground_presets(repo_root / "playground" / "web" / "samples.js"))
    dsls.append(("torture_112kw_collisions", build_torture_dsl()))
    return dsls


def _to_mbt_multiline(s: str) -> str:
    return "\n".join(f"    #|{line}" for line in re.split(r"\r\n|\n|\r", s))


def check_generated_modules(
    repo_root: Path,
    emitted: dict[str, str],
    *,
    target: str = "wasm-gc",
) -> list[str]:
    """Compiles a mapping of `{module_name: generated_mbt_code}` with `moon check --deny-warn`."""
    if not emitted:
        raise ValueError("check_generated_modules requires at least one module")
    for name in emitted:
        if not _MODULE_NAME_RE.match(name):
            raise ValueError(f"Invalid generated module name: {name!r}")

    core_ver = _read_datalog_version(repo_root)
    datalog_rel = (repo_root / "datalog").resolve().as_posix()
    moon = _moon_bin()
    clean_env = _clean_moon_env()

    with tempfile.TemporaryDirectory(prefix="latticelog_codegen_chk_") as tmp_str:
        check_ws = Path(tmp_str) / "check_ws"
        check_ws.mkdir(parents=True, exist_ok=True)
        members = [f"  {json.dumps(datalog_rel)},"]
        checked_names: list[str] = []
        for name, code in emitted.items():
            pkg_dir = check_ws / f"gen_{name}"
            pkg_dir.mkdir(parents=True, exist_ok=True)
            (pkg_dir / "moon.mod").write_text(
                f'name = "gen/{name}"\nversion = "0.1.0"\n'
                f'import {{\n  "wehhew/latticelog@{core_ver}",\n}}\n'
                f'warnings = "{STRICT_WARNINGS}"\n',
                encoding="utf-8",
            )
            pkg_imports = ['  "wehhew/latticelog",']
            if "@debug." in code:
                pkg_imports.append('  "moonbitlang/core/debug",')
            if "@json." in code:
                pkg_imports.append('  "moonbitlang/core/json",')
            (pkg_dir / "moon.pkg").write_text(
                "import {\n" + "\n".join(pkg_imports) + "\n}\n",
                encoding="utf-8",
            )
            (pkg_dir / "bindings.mbt").write_text(code, encoding="utf-8")
            members.append(f'  {json.dumps(f"gen_{name}")},')
            checked_names.append(name)

        (check_ws / "moon.work").write_text(
            "members = [\n" + "\n".join(members) + "\n]\n",
            encoding="utf-8",
        )

        chk_res = subprocess.run(
            [moon, "check", "--deny-warn", "--no-mbti", "--target", target],
            cwd=check_ws,
            env=clean_env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if chk_res.returncode != 0:
            raise RuntimeError(
                f"Generated bindings failed `moon check --deny-warn --no-mbti --target {target}` "
                f"(exit {chk_res.returncode}):\nSTDOUT:\n{chk_res.stdout}\nSTDERR:\n{chk_res.stderr}"
            )

        # Anti-fake-green check: confirm moon actually compiled `gen/<name>/<name>.mi` for every module
        build_target_dir = check_ws / "_build" / target
        missing_mi: list[str] = []
        for name in checked_names:
            found = (
                list(build_target_dir.rglob(f"gen/{name}/{name}.mi"))
                if build_target_dir.is_dir()
                else []
            )
            if not found:
                missing_mi.append(name)
        if missing_mi:
            raise RuntimeError(
                f"`moon check` exited 0 but produced no `gen/<name>/<name>.mi` artifact for module(s): {missing_mi}"
            )

        return checked_names


def _find_tsc_bin(repo_root: Path) -> str | None:
    tools_dir = os.environ.get("LATTICELOG_NPM_TOOLS_DIR")
    ext = ".cmd" if os.name == "nt" else ""
    candidates: list[Path] = []
    if tools_dir:
        candidates.append(Path(tools_dir) / "node_modules" / ".bin" / f"tsc{ext}")
    candidates.append(repo_root / "bindings" / "js" / "node_modules" / ".bin" / f"tsc{ext}")
    for c in candidates:
        if c.is_file():
            return str(c)
    return shutil.which("tsc")


def check_generated_typescript_modules(
    repo_root: Path,
    emitted_ts: dict[str, str],
) -> list[str]:
    """Type-checks emitted TypeScript binding modules with `tsc --noEmit --strict`."""
    if not emitted_ts:
        raise ValueError("check_generated_typescript_modules requires at least one module")
    tsc = _find_tsc_bin(repo_root)
    if not tsc:
        raise RuntimeError(
            "TypeScript compiler (`tsc`) not found; install typescript or set LATTICELOG_NPM_TOOLS_DIR"
        )
    core_dts = repo_root / "bindings" / "js" / "dist" / "index.d.ts"
    if not core_dts.is_file():
        raise RuntimeError(
            f"Missing built @latticelog/core types at {core_dts}; run `node scripts/build_npm_core.mjs` first"
        )

    with tempfile.TemporaryDirectory(prefix="latticelog_ts_codegen_chk_") as tmp_str:
        tmp = Path(tmp_str)
        (tmp / "package.json").write_text('{"type": "module"}\n', encoding="utf-8")
        # Provide a local node_modules/@latticelog/core package pointing at bindings/js/dist
        pkg_root = tmp / "node_modules" / "@latticelog" / "core"
        pkg_root.mkdir(parents=True, exist_ok=True)
        dist_dir = (repo_root / "bindings" / "js" / "dist").resolve()
        shutil.copytree(dist_dir, pkg_root / "dist")
        shutil.copy2(repo_root / "bindings" / "js" / "package.json", pkg_root / "package.json")

        ts_files: list[str] = []
        for name, code in emitted_ts.items():
            if not _MODULE_NAME_RE.match(name):
                raise ValueError(f"Invalid generated TypeScript module name: {name!r}")
            fname = f"{name}.ts"
            (tmp / fname).write_text(code, encoding="utf-8")
            ts_files.append(fname)

        tsconfig = {
            "compilerOptions": {
                "target": "ES2022",
                "module": "NodeNext",
                "moduleResolution": "NodeNext",
                "lib": ["ES2022"],
                "types": [],
                "strict": True,
                "noUnusedLocals": True,
                "noUnusedParameters": True,
                "noImplicitReturns": True,
                "skipLibCheck": False,
                "noEmit": True,
            },
            "include": ts_files,
        }
        (tmp / "tsconfig.json").write_text(json.dumps(tsconfig, indent=2) + "\n", encoding="utf-8")

        res = subprocess.run(
            [tsc, "--project", str(tmp / "tsconfig.json")],
            cwd=tmp,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if res.returncode != 0:
            raise RuntimeError(
                f"Generated TypeScript bindings failed `tsc --noEmit --strict` "
                f"(exit {res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )
        return sorted(emitted_ts.keys())


def _parse_emitted_blocks(
    stdout: str,
    begin_marker: str,
    end_marker: str,
    required_substr: str,
    expected_names: list[str],
) -> dict[str, str]:
    emitted: dict[str, str] = {}
    cur_name: str | None = None
    cur_lines: list[str] = []
    for line in re.split(r"\r\n|\n|\r", stdout):
        if line.startswith(begin_marker) and line.endswith(">>>"):
            if cur_name is not None:
                raise RuntimeError(f"Unclosed codegen block `{cur_name}` before `{line}`")
            next_name = line[len(begin_marker) : -3]
            if next_name in emitted:
                raise RuntimeError(f"Duplicate emitted module `{next_name}`")
            cur_name = next_name
            cur_lines = []
        elif line == end_marker:
            if cur_name is None:
                raise RuntimeError("Unexpected end marker without matching begin marker")
            code = "\n".join(cur_lines).strip() + "\n"
            if required_substr not in code:
                raise RuntimeError(
                    f"Emitted module `{cur_name}` missing expected declaration `{required_substr}`"
                )
            emitted[cur_name] = code
            cur_name = None
            cur_lines = []
        elif cur_name is not None:
            cur_lines.append(line)

    if cur_name is not None:
        raise RuntimeError(f"Unclosed codegen block `{cur_name}` at EOF")
    if set(emitted.keys()) != set(expected_names):
        raise RuntimeError(
            f"Emitted modules mismatch: expected {sorted(expected_names)}, got {sorted(emitted.keys())}"
        )
    return emitted


def verify_codegen(
    repo_root: Path = REPO_ROOT,
    *,
    target: str = "wasm-gc",
    verify_ts: bool = False,
) -> list[str]:
    """Generates MoonBit (and optionally TypeScript) bindings for all ecosystem + torture DSLs and live-checks them."""
    core_ver = _read_datalog_version(repo_root)
    external_dsls = collect_ecosystem_dsls(repo_root)
    moon = _moon_bin()
    clean_env = _clean_moon_env()

    with tempfile.TemporaryDirectory(prefix="latticelog_codegen_gate_") as tmp_str:
        tmp = Path(tmp_str)
        gen_ws = tmp / "gen_ws"
        emitter_dir = gen_ws / "emitter"
        emitter_dir.mkdir(parents=True, exist_ok=True)

        datalog_rel = (repo_root / "datalog").resolve().as_posix()
        codegen_rel = (repo_root / "tools" / "codegen").resolve().as_posix()
        akit_rel = (repo_root / "tools" / "analysis_kit").resolve().as_posix()

        (gen_ws / "moon.work").write_text(
            "members = [\n"
            f"  {json.dumps(datalog_rel)},\n"
            f"  {json.dumps(codegen_rel)},\n"
            f"  {json.dumps(akit_rel)},\n"
            '  "emitter",\n'
            "]\n",
            encoding="utf-8",
        )
        (emitter_dir / "moon.mod").write_text(
            f'name = "verify/emitter"\nversion = "0.1.0"\nimport {{\n'
            f'  "wehhew/latticelog@{core_ver}",\n'
            f'  "wehhew/latticelog_codegen@{core_ver}",\n'
            f'  "wehhew/latticelog_analysis_kit@{core_ver}",\n'
            f"}}\n",
            encoding="utf-8",
        )
        (emitter_dir / "moon.pkg").write_text(
            'import {\n'
            '  "wehhew/latticelog_codegen",\n'
            '  "wehhew/latticelog_analysis_kit",\n'
            '}\n\npkgtype(kind: "executable")\n',
            encoding="utf-8",
        )

        # Build emitter/main.mbt emitting every DSL delimited by unique markers
        begin_marker = "<<<CODEGEN_FILE_BEGIN:"
        end_marker = "<<<CODEGEN_FILE_END>>>"
        ts_begin_marker = "<<<TS_CODEGEN_FILE_BEGIN:"
        ts_end_marker = "<<<TS_CODEGEN_FILE_END>>>"
        expected_names: list[str] = [
            "akit_taint",
            "akit_const_prop",
            "akit_interval_bounds",
            "akit_resource_lifecycle",
        ]
        cases_code: list[str] = [
            '    ("akit_taint", @latticelog_analysis_kit.taint_analysis_program()),',
            '    ("akit_const_prop", @latticelog_analysis_kit.const_prop_program()),',
            '    ("akit_interval_bounds", @latticelog_analysis_kit.interval_bounds_program()),',
            '    ("akit_resource_lifecycle", @latticelog_analysis_kit.resource_lifecycle_program()),',
        ]
        for name, dsl in external_dsls:
            expected_names.append(name)
            cases_code.append(f'    ({json.dumps(name)}, (\n{_to_mbt_multiline(dsl)}\n    )),')

        ts_emit_block = ""
        if verify_ts:
            ts_emit_block = (
                "      let generated_ts = @latticelog_codegen.generate_typescript_bindings(dsl)\n"
                f'      println("{ts_begin_marker}" + name + ">>>")\n'
                "      println(generated_ts)\n"
                f'      println("{ts_end_marker}")\n'
            )

        main_mbt = (
            "///|\n"
            "fn main {\n"
            "  let cases : Array[(String, String)] = [\n"
            + "\n".join(cases_code)
            + "\n  ]\n"
            "  for pair in cases {\n"
            "    let (name, dsl) = pair\n"
            "    try {\n"
            "      let generated = @latticelog_codegen.generate_moonbit_bindings(dsl)\n"
            f'      println("{begin_marker}" + name + ">>>")\n'
            "      println(generated)\n"
            f'      println("{end_marker}")\n'
            + ts_emit_block
            + "    } catch {\n"
            '      e => abort("codegen failed on " + name + ": " + e.format_diagnostic())\n'
            "    }\n"
            "  }\n"
            "}\n"
        )
        (emitter_dir / "main.mbt").write_text(main_mbt, encoding="utf-8")

        # Always run emitter on wasm-gc (uses bundled moonrun, no Node/C toolchain needed)
        emit_res = subprocess.run(
            [moon, "run", "--target", "wasm-gc", "emitter"],
            cwd=gen_ws,
            env=clean_env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if emit_res.returncode != 0:
            raise RuntimeError(
                f"Codegen emitter failed (exit {emit_res.returncode}):\n"
                f"STDOUT:\n{emit_res.stdout}\nSTDERR:\n{emit_res.stderr}"
            )

        emitted = _parse_emitted_blocks(
            emit_res.stdout,
            begin_marker,
            end_marker,
            "pub(all) struct ",
            expected_names,
        )
        checked = check_generated_modules(repo_root, emitted, target=target)

        if verify_ts:
            emitted_ts = _parse_emitted_blocks(
                emit_res.stdout,
                ts_begin_marker,
                ts_end_marker,
                "export interface ",
                expected_names,
            )
            check_generated_typescript_modules(repo_root, emitted_ts)

        return checked


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify tools/codegen generated MoonBit and TypeScript bindings with live compilers."
    )
    parser.add_argument(
        "--target",
        default="wasm-gc",
        help="MoonBit target for moon check --deny-warn (default: wasm-gc).",
    )
    parser.add_argument(
        "--verify-ts",
        action="store_true",
        help="Also generate TypeScript wrappers and verify all modules with `tsc --noEmit --strict`.",
    )
    args = parser.parse_args(argv)
    try:
        checked = verify_codegen(REPO_ROOT, target=args.target, verify_ts=args.verify_ts)
    except Exception as exc:
        print(f"[FAIL] codegen compilation gate failed:\n{exc}", file=sys.stderr)
        return 1
    ts_note = " + `tsc --noEmit --strict`" if args.verify_ts else ""
    print(
        f"[PASS] tools/codegen live `moon check --deny-warn --target {args.target}`{ts_note} verified "
        f"{len(checked)} module(s): {', '.join(checked)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
