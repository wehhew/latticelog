#!/usr/bin/env python3
"""Cross-module version lock verifier for `wehhew/latticelog`.

Uses `datalog/moon.mod` `version` as the single source of truth and verifies
that all standalone MoonBit modules, `@latticelog/core` JS/TS manifests, and
build scripts stay 100% synchronized.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys

REPO_ROOT = Path(__file__).resolve().parents[1]

_MOD_VERSION_RE = re.compile(r'^version\s*=\s*"([^"]+)"', re.MULTILINE)
_DATALOG_DEP_RE = re.compile(r'"wehhew/latticelog@([^"]+)"')
_TS_VERSION_RE = re.compile(r'export\s+const\s+VERSION(?:\s*:\s*string)?\s*=\s*["\']([^"\']+)["\']')
_MJS_EXPECTED_RE = re.compile(r'EXPECTED_VERSION\s*=\s*["\']([^"\']+)["\']')


def _read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def _extract_single(pattern: re.Pattern[str], text: str) -> str | None:
    m = pattern.search(text)
    return m.group(1) if m else None


def check_version_sync(repo_root: Path = REPO_ROOT) -> tuple[str | None, list[str]]:
    """Checks all tracked manifests and build scripts against `datalog/moon.mod`.

    Returns `(expected_version, errors)`.
    """
    errors: list[str] = []
    datalog_mod = repo_root / "datalog" / "moon.mod"
    if not datalog_mod.is_file():
        return None, ["missing source-of-truth manifest: datalog/moon.mod"]

    expected = _extract_single(_MOD_VERSION_RE, _read_text(datalog_mod))
    if not expected:
        return None, ["failed to parse version from datalog/moon.mod"]

    # 1. Standalone MoonBit modules (module version + wehhew/latticelog@<ver> dependency)
    moon_modules: list[Path] = [
        repo_root / "playground" / "moon.mod",
        repo_root / "bindings" / "js" / "bridge" / "moon.mod",
    ]
    tools_dir = repo_root / "tools"
    if tools_dir.is_dir():
        for d in sorted(tools_dir.iterdir()):
            mod_path = d / "moon.mod"
            if d.is_dir() and mod_path.is_file():
                moon_modules.append(mod_path)

    for mod_path in moon_modules:
        rel = mod_path.relative_to(repo_root).as_posix()
        if not mod_path.is_file():
            errors.append(f"[missing] {rel}")
            continue
        text = _read_text(mod_path)
        ver = _extract_single(_MOD_VERSION_RE, text)
        if ver != expected:
            errors.append(f"[version-mismatch] {rel}: version={ver!r} (expected {expected!r})")
        dep = _extract_single(_DATALOG_DEP_RE, text)
        if dep != expected:
            errors.append(
                f"[dep-mismatch] {rel}: wehhew/latticelog@{dep or '<missing>'} (expected {expected!r})"
            )

    # 2. bindings/js/package.json
    pkg_json_path = repo_root / "bindings" / "js" / "package.json"
    pkg_rel = pkg_json_path.relative_to(repo_root).as_posix()
    if not pkg_json_path.is_file():
        errors.append(f"[missing] {pkg_rel}")
    else:
        try:
            pkg = json.loads(_read_text(pkg_json_path))
        except json.JSONDecodeError as exc:
            errors.append(f"[invalid-json] {pkg_rel}: {exc}")
        else:
            if pkg.get("version") != expected:
                errors.append(
                    f"[version-mismatch] {pkg_rel}: version={pkg.get('version')!r} (expected {expected!r})"
                )

    # 3. bindings/js/src/index.ts (`VERSION`)
    index_ts_path = repo_root / "bindings" / "js" / "src" / "index.ts"
    index_rel = index_ts_path.relative_to(repo_root).as_posix()
    if not index_ts_path.is_file():
        errors.append(f"[missing] {index_rel}")
    else:
        ts_ver = _extract_single(_TS_VERSION_RE, _read_text(index_ts_path))
        if ts_ver != expected:
            errors.append(f"[version-mismatch] {index_rel}: VERSION={ts_ver!r} (expected {expected!r})")

    # 4. Build scripts (`EXPECTED_VERSION`)
    for script_name in ("build_playground.mjs", "build_npm_core.mjs"):
        script_path = repo_root / "scripts" / script_name
        script_rel = script_path.relative_to(repo_root).as_posix()
        if not script_path.is_file():
            errors.append(f"[missing] {script_rel}")
            continue
        s_ver = _extract_single(_MJS_EXPECTED_RE, _read_text(script_path))
        if s_ver != expected:
            errors.append(
                f"[version-mismatch] {script_rel}: EXPECTED_VERSION={s_ver!r} (expected {expected!r})"
            )

    return expected, errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify cross-module version synchronization.")
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=REPO_ROOT,
        help="Optional repository root override (default: detected repo root).",
    )
    args = parser.parse_args(argv)

    expected, errors = check_version_sync(args.repo_root.resolve())
    if errors:
        print(
            f"Version sync check FAILED (expected {expected!r}, {len(errors)} issue(s)):",
            file=sys.stderr,
        )
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(f"Version sync check PASSED (all modules & scripts aligned at {expected}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
