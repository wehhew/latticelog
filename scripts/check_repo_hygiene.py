#!/usr/bin/env python3
"""Repository hygiene, encoding, and secret/path leak gate for `latticelog`.

Checks all `git ls-files` tracked files:
1. Encoding & line endings:
   - Strictly valid UTF-8 with zero UTF-8 BOM (`0xEF 0xBB 0xBF`).
   - Strictly Unix LF (`\\n`); CRLF (`\\r\\n`) is allowed ONLY for `*.ps1`.
2. Forbidden tracked paths & binary build artifacts:
   - Blocks `_build/`, `target/`, `.mooncakes/`, `playground/web/dist/*`,
     `bindings/js/dist/*`, `bindings/js/node_modules/*`, `.env`, `.env.*`
     (except `.env.example`), `*.wasm`, `*.exe`, `*.lib`, `*.exp`, `*.obj`, `*.pdb`.
3. High-confidence secret & local absolute path scan:
   - Blocks leaked token prefixes (`ghp_`, `gho_`, `github_pat_`, PEM private keys)
     and host absolute paths (`<drive>:\\Users\\`, `<drive>:/Users/`).
   - Lines annotated with `# hygiene: allow` or `// hygiene: allow` are exempt.
4. Local hook executable bit:
   - `.githooks/pre-push` must remain mode `100755` in the Git index so Linux
     honors `core.hooksPath` (Windows checkouts must not silently strip `+x`).
"""

from __future__ import annotations

import fnmatch
from pathlib import Path
import re
import subprocess
import sys

REPO_ROOT = Path(__file__).resolve().parents[1]

_BINARY_EXTENSIONS: frozenset[str] = frozenset(
    {
        ".png",
        ".jpg",
        ".jpeg",
        ".gif",
        ".webp",
        ".ico",
        ".pdf",
        ".zip",
        ".gz",
        ".tar",
        ".7z",
    }
)

_FORBIDDEN_GLOBS: tuple[str, ...] = (
    "_build/*",
    "*/_build/*",
    "target/*",
    "*/target/*",
    ".mooncakes/*",
    "*/.mooncakes/*",
    "playground/web/dist/*",
    "examples/k8s_yaml_audit/web/dist/*",
    "bindings/js/dist/*",
    "bindings/js/node_modules/*",
    "bindings/wasm-universal/dist/*",
    "tools/cli/dist/*",
    "tools/lsp/dist/*",
    "tools/lsp/node_modules/*",
    "editors/vscode/dist/*",
    "editors/vscode/node_modules/*",
    "node_modules/*",
    "*/node_modules/*",
    "*.tgz",
    "*.vsix",
    "*.tsbuildinfo",
    ".env",
    ".env.*",
    "*.wasm",
    "*.exe",
    "*.lib",
    "*.exp",
    "*.obj",
    "*.pdb",
)

_SECRET_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("GitHub classic PAT", re.compile(r"\bgh[po]_[A-Za-z0-9]{20,}\b")),
    ("GitHub fine-grained PAT", re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}\b")),
    ("PEM private key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
    ("Windows host user path", re.compile(r"[A-Za-z]:[/\\]Users[/\\][^\s\"'`]+")),
)


def _git_tracked_files() -> list[str]:
    proc = subprocess.run(
        ["git", "ls-files", "-z"],
        cwd=REPO_ROOT,
        capture_output=True,
        check=True,
    )
    raw = proc.stdout.decode("utf-8")
    return [p for p in raw.split("\0") if p]


def _check_pre_push_executable(errors: list[str]) -> None:
    """Ensure `.githooks/pre-push` stays executable in the Git index (`100755`)."""
    proc = subprocess.run(
        ["git", "ls-files", "-s", "--", ".githooks/pre-push"],
        cwd=REPO_ROOT,
        capture_output=True,
        check=True,
    )
    line = proc.stdout.decode("utf-8").strip()
    if not line:
        errors.append("[hook-mode] .githooks/pre-push is not tracked by Git")
        return
    mode = line.split(None, 1)[0]
    if mode != "100755":
        errors.append(
            "[hook-mode] .githooks/pre-push must be executable in the Git index "
            f"(expected mode 100755, got {mode}); "
            "run: git update-index --chmod=+x .githooks/pre-push"
        )


def main() -> int:
    errors: list[str] = []
    tracked = _git_tracked_files()
    _check_pre_push_executable(errors)

    for rel in tracked:
        if rel == ".env.example":
            pass
        elif any(fnmatch.fnmatch(rel, pat) for pat in _FORBIDDEN_GLOBS):
            errors.append(f"[forbidden-path] {rel}")
            continue

        path = REPO_ROOT / rel
        if not path.is_file():
            continue
        if path.suffix.lower() in _BINARY_EXTENSIONS:
            continue

        data = path.read_bytes()
        if data.startswith(b"\xef\xbb\xbf"):
            errors.append(f"[utf8-bom] {rel} contains a UTF-8 BOM")

        allow_crlf = path.suffix.lower() == ".ps1"
        if b"\r\n" in data and not allow_crlf:
            errors.append(f"[crlf] {rel} contains CRLF line endings (expected Unix LF)")

        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError as exc:
            errors.append(f"[invalid-utf8] {rel}: {exc}")
            continue

        if rel == "scripts/check_repo_hygiene.py":
            continue

        for lineno, line in enumerate(text.splitlines(), start=1):
            if "hygiene: allow" in line:
                continue
            for label, rx in _SECRET_PATTERNS:
                if rx.search(line):
                    errors.append(f"[leak:{label}] {rel}:{lineno}")

    if errors:
        print(f"Repository hygiene check FAILED ({len(errors)} issue(s)):", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(f"Repository hygiene check PASSED ({len(tracked)} tracked files verified).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
