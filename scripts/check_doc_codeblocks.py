#!/usr/bin/env python3
"""Live validator for `datalog` / `dl` fenced codeblocks in repository Markdown docs.

Scans `README.md`, `README.zh-CN.md`, `bindings/js/README.md`, `docs/*.md`, and
`docs/zh/*.md` for fenced ```datalog / ```dl blocks and validates each block in
a single Node.js subprocess via the built `@latticelog/core` `validateProgram()`.

Supported directive comments placed on the non-empty line immediately preceding
an opening ```datalog / ```dl fence:
  - (none): `validateProgram(src)` MUST succeed.
  - `<!-- doc-test: expect-error=E006 -->` (or comma-separated codes e.g. `E004,E006`):
    `validateProgram(src)` MUST throw a `DatalogError` matching one of the listed codes.
  - `<!-- doc-test: skip -->` (or `<!-- doc-test: skip reason="..." -->`):
    explicitly exempts intentionally partial syntax fragments.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import re
import subprocess
import sys

REPO_ROOT = Path(__file__).resolve().parents[1]

_OPEN_FENCE_RE = re.compile(r"^(`{3,})(datalog|dl)\s*$")
_DIRECTIVE_RE = re.compile(r"^\s*<!--\s*doc-test:\s*(.*?)\s*-->\s*$")
_EXPECT_ERR_RE = re.compile(r"^expect-error=([A-Za-z0-9_,-]+)(?:\s+.*)?$")
_SKIP_RE = re.compile(r"^skip(?:\s+.*)?$")


@dataclass(frozen=True)
class DocCodeBlock:
    file: str
    line: int
    lang: str
    mode: str  # "pass" | "expect-error" | "skip"
    expected_errors: tuple[str, ...]
    code: str


def discover_doc_files(repo_root: Path = REPO_ROOT) -> list[Path]:
    candidates: list[Path] = [
        repo_root / "README.md",
        repo_root / "README.zh-CN.md",
        repo_root / "datalog" / "README.md",
        repo_root / "datalog" / "lattice" / "README.md",
        repo_root / "bindings" / "js" / "README.md",
    ]
    docs_dir = repo_root / "docs"
    if docs_dir.is_dir():
        candidates.extend(sorted(docs_dir.glob("*.md")))
    docs_zh_dir = docs_dir / "zh"
    if docs_zh_dir.is_dir():
        candidates.extend(sorted(docs_zh_dir.glob("*.md")))
    return [p for p in candidates if p.is_file()]


def parse_directive_line(line: str) -> tuple[str, tuple[str, ...]] | None:
    """Parses a `<!-- doc-test: ... -->` directive line.

    Returns `(mode, expected_errors)` or `None` if `line` is not a directive.
    Raises `ValueError` on malformed `doc-test:` directives.
    """
    m = _DIRECTIVE_RE.match(line)
    if not m:
        return None
    body = m.group(1).strip()
    if _SKIP_RE.match(body):
        return ("skip", ())
    m_err = _EXPECT_ERR_RE.match(body)
    if m_err:
        codes = tuple(c.strip() for c in m_err.group(1).split(",") if c.strip())
        if not codes:
            raise ValueError(f"empty expect-error code list in directive: {line!r}")
        return ("expect-error", codes)
    raise ValueError(f"unsupported doc-test directive: {line!r}")


def extract_codeblocks_from_text(rel_path: str, text: str) -> list[DocCodeBlock]:
    lines = text.splitlines()
    blocks: list[DocCodeBlock] = []
    i = 0
    n = len(lines)
    while i < n:
        stripped = lines[i].strip()
        m_open = _OPEN_FENCE_RE.match(stripped)
        if not m_open:
            i += 1
            continue

        fence_marker = m_open.group(1)
        lang = m_open.group(2)
        open_line = i + 1

        # Inspect closest preceding non-empty line for a doc-test directive
        mode = "pass"
        expected_errors: tuple[str, ...] = ()
        prev_idx = i - 1
        while prev_idx >= 0 and lines[prev_idx].strip() == "":
            prev_idx -= 1
        if prev_idx >= 0:
            parsed = parse_directive_line(lines[prev_idx])
            if parsed is not None:
                mode, expected_errors = parsed

        body_lines: list[str] = []
        i += 1
        close_re = re.compile(rf"^{re.escape(fence_marker)}\s*$")
        while i < n and not close_re.match(lines[i].strip()):
            body_lines.append(lines[i])
            i += 1
        if i >= n:
            raise ValueError(f"unclosed ```{lang} fence in {rel_path}:{open_line}")
        i += 1  # consume closing fence

        blocks.append(
            DocCodeBlock(
                file=rel_path,
                line=open_line,
                lang=lang,
                mode=mode,
                expected_errors=expected_errors,
                code="\n".join(body_lines) + "\n",
            )
        )
    return blocks


def collect_doc_codeblocks(repo_root: Path = REPO_ROOT) -> list[DocCodeBlock]:
    blocks: list[DocCodeBlock] = []
    for path in discover_doc_files(repo_root):
        rel = path.relative_to(repo_root).as_posix()
        text = path.read_text(encoding="utf-8")
        blocks.extend(extract_codeblocks_from_text(rel, text))
    return blocks


_NODE_VALIDATOR_SCRIPT = r"""
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const [coreEntry, payloadPath] = process.argv.slice(1);
const { validateProgram, DatalogError } = await import(pathToFileURL(coreEntry).href);
const items = JSON.parse(fs.readFileSync(payloadPath, "utf8"));
const results = [];

for (const item of items) {
  if (item.mode === "skip") {
    results.push({ id: item.id, ok: true, status: "skipped" });
    continue;
  }
  try {
    validateProgram(item.code);
    if (item.mode === "pass") {
      results.push({ id: item.id, ok: true, status: "passed" });
    } else {
      results.push({
        id: item.id,
        ok: false,
        status: "unexpected-pass",
        detail: `expected error in [${item.expected_errors.join(", ")}] but validateProgram succeeded`,
      });
    }
  } catch (err) {
    const code = err instanceof DatalogError ? err.code : String(err?.code ?? "UNKNOWN");
    const msg = err?.message ?? String(err);
    if (item.mode === "expect-error" && item.expected_errors.includes(code)) {
      results.push({ id: item.id, ok: true, status: "expected-error", code });
    } else if (item.mode === "expect-error") {
      results.push({
        id: item.id,
        ok: false,
        status: "wrong-error",
        detail: `expected [${item.expected_errors.join(", ")}], got ${code}: ${msg}`,
      });
    } else {
      results.push({
        id: item.id,
        ok: false,
        status: "unexpected-error",
        detail: `${code}: ${msg}`,
      });
    }
  }
}

process.stdout.write(JSON.stringify(results));
"""


def validate_codeblocks_with_node(
    blocks: list[DocCodeBlock],
    core_entry: Path,
    node_bin: str = "node",
) -> list[dict]:
    if not core_entry.is_file():
        raise FileNotFoundError(
            f"Built @latticelog/core entry not found at {core_entry.as_posix()}; "
            "run `node scripts/build_npm_core.mjs` first."
        )
    import tempfile

    payload = [
        {
            "id": idx,
            "file": b.file,
            "line": b.line,
            "mode": b.mode,
            "expected_errors": list(b.expected_errors),
            "code": b.code,
        }
        for idx, b in enumerate(blocks)
    ]
    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".json", encoding="utf-8", delete=False
    ) as tf:
        json.dump(payload, tf)
        payload_path = Path(tf.name)
    try:
        proc = subprocess.run(
            [
                node_bin,
                "--input-type=module",
                "-e",
                _NODE_VALIDATOR_SCRIPT,
                str(core_entry.resolve()),
                str(payload_path),
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"Node doc-block validator failed (rc={proc.returncode}): {proc.stderr or proc.stdout}"
            )
        return json.loads(proc.stdout)
    finally:
        payload_path.unlink(missing_ok=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Validate all ```datalog / ```dl codeblocks in docs via @latticelog/core."
    )
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT)
    parser.add_argument(
        "--core-entry",
        type=Path,
        default=None,
        help="Path to built bindings/js/dist/index.js (default: <repo-root>/bindings/js/dist/index.js).",
    )
    parser.add_argument("--node", default="node", help="Node executable name or path.")
    args = parser.parse_args(argv)

    root = args.repo_root.resolve()
    core_entry = args.core_entry or (root / "bindings" / "js" / "dist" / "index.js")
    blocks = collect_doc_codeblocks(root)
    if not blocks:
        print("Doc codeblock check FAILED: discovered 0 datalog/dl blocks.", file=sys.stderr)
        return 1

    results = validate_codeblocks_with_node(blocks, core_entry, node_bin=args.node)
    passed = 0
    expected_err = 0
    skipped = 0
    failures: list[str] = []

    for blk, res in zip(blocks, results):
        st = res["status"]
        if res["ok"]:
            if st == "passed":
                passed += 1
            elif st == "expected-error":
                expected_err += 1
            elif st == "skipped":
                skipped += 1
        else:
            failures.append(f"{blk.file}:{blk.line} [{st}] {res.get('detail', '')}")

    if failures:
        print(
            f"Doc codeblock check FAILED ({len(failures)} failure(s) out of {len(blocks)} blocks; "
            f"passed={passed}, expect-error={expected_err}, skipped={skipped}):",
            file=sys.stderr,
        )
        for f in failures:
            print(f"  - {f}", file=sys.stderr)
        return 1

    print(
        f"Doc codeblock check PASSED: {len(blocks)} total blocks "
        f"(passed={passed}, expect-error={expected_err}, skipped={skipped})."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
