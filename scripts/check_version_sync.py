#!/usr/bin/env python3
"""Cross-module version lock verifier for `wehhew/latticelog`.

Uses `datalog/moon.mod` `version` as the single source of truth for all MoonBit
modules and build-script `EXPECTED_VERSION` checks, while enforcing a strict
3-way equality and compatible patch SemVer lock (`js_major == core_major`,
`js_minor == core_minor`, `js_patch >= core_patch`) across `@latticelog/core`
(`bindings/js/package.json`, `bindings/js/src/index.ts`, and
`scripts/build_npm_core.mjs` `EXPECTED_PACKAGE_VERSION`).
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys

REPO_ROOT = Path(__file__).resolve().parents[1]

_STRICT_SEMVER_RE = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\Z")
_MOD_VERSION_RE = re.compile(r'^version\s*=\s*"([^"]+)"', re.MULTILINE)
_DATALOG_DEP_RE = re.compile(r'"wehhew/latticelog@([^"]+)"')
_INTERNAL_DEP_RE = re.compile(r'"(wehhew/latticelog(?:_[a-z0-9_]+)?)@([^"]+)"')
_LIB_VERSION_RE = re.compile(
    r'pub\s+fn\s+version\s*\(\s*\)\s*->\s*String\s*\{\s*"([^"]+)"\s*\}',
    re.DOTALL,
)
_WIT_PACKAGE_RE = re.compile(
    r'^\s*package\s+wehhew:latticelog@([^;\s]+)\s*;',
    re.MULTILINE,
)
_TS_VERSION_RE = re.compile(
    r'^export\s+const\s+VERSION(?:\s*:\s*string)?\s*=\s*["\']([^"\']+)["\']',
    re.MULTILINE,
)
_MJS_EXPECTED_RE = re.compile(
    r'^(?:export\s+)?const\s+EXPECTED_VERSION\s*=\s*["\']([^"\']+)["\']',
    re.MULTILINE,
)
_MJS_EXPECTED_PKG_RE = re.compile(
    r'^(?:export\s+)?const\s+EXPECTED_PACKAGE_VERSION\s*=\s*["\']([^"\']+)["\']',
    re.MULTILINE,
)


def _read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def _extract_single(pattern: re.Pattern[str], text: str) -> str | None:
    m = pattern.search(text)
    return m.group(1) if m else None


def _parse_strict_semver(ver: str) -> tuple[int, int, int] | None:
    m = _STRICT_SEMVER_RE.fullmatch(ver)
    if not m:
        return None
    return int(m.group(1)), int(m.group(2)), int(m.group(3))


def check_version_sync(repo_root: Path = REPO_ROOT) -> tuple[str | None, list[str]]:
    """Checks all tracked manifests and build scripts against `datalog/moon.mod`.

    Returns `(expected_core_version, errors)`.
    """
    errors: list[str] = []
    datalog_mod = repo_root / "datalog" / "moon.mod"
    if not datalog_mod.is_file():
        return None, ["missing source-of-truth manifest: datalog/moon.mod"]

    expected = _extract_single(_MOD_VERSION_RE, _read_text(datalog_mod))
    if not expected:
        return None, ["failed to parse version from datalog/moon.mod"]

    core_semver = _parse_strict_semver(expected)
    if core_semver is None:
        return expected, [
            f"[invalid-semver] datalog/moon.mod: version={expected!r} "
            "(must be canonical SemVer MAJOR.MINOR.PATCH with ASCII digits and no leading zeros)"
        ]

    # 1. Core runtime `version()` + standalone MoonBit modules (module version + wehhew/latticelog*@<ver>)
    lib_mbt = repo_root / "datalog" / "lib.mbt"
    if not lib_mbt.is_file():
        errors.append("[missing] datalog/lib.mbt")
    else:
        lib_ver = _extract_single(_LIB_VERSION_RE, _read_text(lib_mbt))
        if lib_ver != expected:
            errors.append(
                f"[version-mismatch] datalog/lib.mbt: version()={lib_ver!r} (expected {expected!r})"
            )

    moon_modules: list[Path] = [
        repo_root / "test" / "moon.mod",
        repo_root / "playground" / "moon.mod",
        repo_root / "bindings" / "js" / "bridge" / "moon.mod",
        repo_root / "bindings" / "wasm-universal" / "moon.mod",
        repo_root / "examples" / "k8s_yaml_audit" / "moon.mod",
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
        for dep_pkg, dep_ver in _INTERNAL_DEP_RE.findall(text):
            if dep_pkg == "wehhew/latticelog":
                continue
            if dep_ver != expected:
                errors.append(
                    f"[dep-mismatch] {rel}: {dep_pkg}@{dep_ver} (expected {expected!r})"
                )

    # 2. Build scripts (`EXPECTED_VERSION` strictly matches core `datalog/moon.mod`)
    build_npm_text: str | None = None
    for script_name in ("build_playground.mjs", "build_npm_core.mjs"):
        script_path = repo_root / "scripts" / script_name
        script_rel = script_path.relative_to(repo_root).as_posix()
        if not script_path.is_file():
            errors.append(f"[missing] {script_rel}")
            continue
        text = _read_text(script_path)
        if script_name == "build_npm_core.mjs":
            build_npm_text = text
        s_ver = _extract_single(_MJS_EXPECTED_RE, text)
        if s_ver != expected:
            errors.append(
                f"[version-mismatch] {script_rel}: EXPECTED_VERSION={s_ver!r} (expected {expected!r})"
            )

    # 3. `@latticelog/core` JS SDK 3-way package version lock + compatible SemVer patch bound
    pkg_json_path = repo_root / "bindings" / "js" / "package.json"
    pkg_rel = pkg_json_path.relative_to(repo_root).as_posix()
    pkg_ver: str | None = None
    if not pkg_json_path.is_file():
        errors.append(f"[missing] {pkg_rel}")
    else:
        try:
            pkg = json.loads(_read_text(pkg_json_path))
        except json.JSONDecodeError as exc:
            errors.append(f"[invalid-json] {pkg_rel}: {exc}")
        else:
            if not isinstance(pkg, dict):
                errors.append(
                    f"[invalid-json] {pkg_rel}: expected JSON object, got {type(pkg).__name__}"
                )
            else:
                raw_pkg_ver = pkg.get("version")
                if isinstance(raw_pkg_ver, str) and raw_pkg_ver:
                    pkg_ver = raw_pkg_ver
                else:
                    errors.append(f"[missing-version] {pkg_rel}: missing string `version`")

    index_ts_path = repo_root / "bindings" / "js" / "src" / "index.ts"
    index_rel = index_ts_path.relative_to(repo_root).as_posix()
    ts_ver: str | None = None
    if not index_ts_path.is_file():
        errors.append(f"[missing] {index_rel}")
    else:
        ts_ver = _extract_single(_TS_VERSION_RE, _read_text(index_ts_path))
        if ts_ver is None:
            errors.append(f"[missing-version] {index_rel}: failed to parse exported `VERSION`")

    npm_rel = "scripts/build_npm_core.mjs"
    mjs_pkg_ver: str | None = None
    if build_npm_text is not None:
        mjs_pkg_ver = _extract_single(_MJS_EXPECTED_PKG_RE, build_npm_text)
        if mjs_pkg_ver is None:
            errors.append(
                f"[missing-version] {npm_rel}: failed to parse `EXPECTED_PACKAGE_VERSION`"
            )

    core_major, core_minor, core_patch = core_semver
    for rel, field_name, val in (
        (pkg_rel, "version", pkg_ver),
        (index_rel, "VERSION", ts_ver),
        (npm_rel, "EXPECTED_PACKAGE_VERSION", mjs_pkg_ver),
    ):
        if val is None:
            continue
        parsed = _parse_strict_semver(val)
        if parsed is None:
            errors.append(
                f"[invalid-semver] {rel}: {field_name}={val!r} "
                "(must be canonical SemVer MAJOR.MINOR.PATCH with ASCII digits and no leading zeros)"
            )
            continue
        js_major, js_minor, js_patch = parsed
        if js_major != core_major or js_minor != core_minor or js_patch < core_patch:
            errors.append(
                f"[semver-compat] {rel}: {field_name}={val!r} incompatible with datalog/moon.mod "
                f"{expected!r} (require major=={core_major}, minor=={core_minor}, patch>={core_patch})"
            )

    if pkg_ver is not None and ts_ver is not None and ts_ver != pkg_ver:
        errors.append(
            f"[js-version-mismatch] {index_rel}: VERSION={ts_ver!r} != {pkg_rel} version={pkg_ver!r}"
        )
    if pkg_ver is not None and mjs_pkg_ver is not None and mjs_pkg_ver != pkg_ver:
        errors.append(
            f"[js-version-mismatch] {npm_rel}: EXPECTED_PACKAGE_VERSION={mjs_pkg_ver!r} "
            f"!= {pkg_rel} version={pkg_ver!r}"
        )
    if (
        pkg_ver is None
        and ts_ver is not None
        and mjs_pkg_ver is not None
        and ts_ver != mjs_pkg_ver
    ):
        errors.append(
            f"[js-version-mismatch] {npm_rel}: EXPECTED_PACKAGE_VERSION={mjs_pkg_ver!r} "
            f"!= {index_rel} VERSION={ts_ver!r}"
        )

    # 4. `@latticelog/cli` optional native launcher package version & 4-platform optionalDependencies
    cli_pkg_path = repo_root / "tools" / "cli" / "npm" / "cli" / "package.json"
    cli_pkg_rel = cli_pkg_path.relative_to(repo_root).as_posix()
    if not cli_pkg_path.is_file():
        errors.append(f"[missing] {cli_pkg_rel}")
    else:
        try:
            cli_pkg = json.loads(_read_text(cli_pkg_path))
        except json.JSONDecodeError as exc:
            errors.append(f"[invalid-json] {cli_pkg_rel}: {exc}")
        else:
            if not isinstance(cli_pkg, dict):
                errors.append(
                    f"[invalid-json] {cli_pkg_rel}: expected JSON object, got {type(cli_pkg).__name__}"
                )
            else:
                cli_ver = cli_pkg.get("version")
                if cli_ver != expected:
                    errors.append(
                        f"[version-mismatch] {cli_pkg_rel}: version={cli_ver!r} (expected {expected!r})"
                    )
                opt = cli_pkg.get("optionalDependencies")
                expected_cli_opts = (
                    "@latticelog/cli-linux-x64",
                    "@latticelog/cli-linux-arm64",
                    "@latticelog/cli-darwin-arm64",
                    "@latticelog/cli-win32-x64",
                )
                if not isinstance(opt, dict):
                    errors.append(
                        f"[missing-version] {cli_pkg_rel}: missing object `optionalDependencies`"
                    )
                else:
                    if set(opt.keys()) != set(expected_cli_opts):
                        errors.append(
                            f"[platform-mismatch] {cli_pkg_rel}: optionalDependencies keys={sorted(opt.keys())} "
                            f"(expected {sorted(expected_cli_opts)})"
                        )
                    for dep_name in expected_cli_opts:
                        if opt.get(dep_name) != expected:
                            errors.append(
                                f"[dep-mismatch] {cli_pkg_rel}: optionalDependencies[{dep_name!r}]={opt.get(dep_name)!r} "
                                f"(expected {expected!r})"
                            )

    # 5. Standalone LSP & VS Code extension manifests locked to core `datalog/moon.mod`
    for rel_pkg in ("tools/lsp/package.json", "editors/vscode/package.json"):
        pkg_path = repo_root / rel_pkg
        if not pkg_path.is_file():
            errors.append(f"[missing] {rel_pkg}")
            continue
        try:
            pkg_obj = json.loads(_read_text(pkg_path))
        except json.JSONDecodeError as exc:
            errors.append(f"[invalid-json] {rel_pkg}: {exc}")
            continue
        if not isinstance(pkg_obj, dict):
            errors.append(
                f"[invalid-json] {rel_pkg}: expected JSON object, got {type(pkg_obj).__name__}"
            )
            continue
        manifest_ver = pkg_obj.get("version")
        if manifest_ver != expected:
            errors.append(
                f"[version-mismatch] {rel_pkg}: version={manifest_ver!r} (expected {expected!r})"
            )

    # 6. Wasm Component Model WIT package declaration locked to core `datalog/moon.mod`
    wit_path = repo_root / "wit" / "latticelog.wit"
    if not wit_path.is_file():
        errors.append("[missing] wit/latticelog.wit")
    else:
        wit_ver = _extract_single(_WIT_PACKAGE_RE, _read_text(wit_path))
        if wit_ver != expected:
            errors.append(
                f"[version-mismatch] wit/latticelog.wit: package wehhew:latticelog@{wit_ver or '<missing>'} (expected {expected!r})"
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

    root = args.repo_root.resolve()
    expected, errors = check_version_sync(root)
    if errors:
        print(
            f"Version sync check FAILED (core expected {expected!r}, {len(errors)} issue(s)):",
            file=sys.stderr,
        )
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    pkg_ver = json.loads(_read_text(root / "bindings" / "js" / "package.json"))["version"]
    print(
        f"Version sync check PASSED (core={expected}, @latticelog/core={pkg_ver})."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
