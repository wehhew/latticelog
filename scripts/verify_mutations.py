#!/usr/bin/env python3
"""Declarative one-click directed mutation verifier for `wehhew/latticelog`.

Features:
- Curated catalog of 20 representative non-equivalent semantic mutants covering all
  core subsystems (semi-naive engine, Kleene 3VL, DedupCut, ProbeIntersectMin,
  ZoneMap dirtying & page-skip boundary, remove_tid hysteresis, narrowing,
  threshold widening, Provenance GC, RFC 8259 Int64 JSON, strict JSON key order,
  ShredExpr::Coalesce, Engine::fork(), E006 dual polarity, parse_int skip-hazard,
  MAX_SET_DEPTH, set_tree_nodes exponential DAG guard, Interval 64-bit 0*+-inf
  saturation, and Pratt parser precedence/associativity).
- Pre-flight clean-worktree check and exact `count == 1` uniqueness validation.
- Mandatory unmutated baseline check (prevents false 100% kills on a broken HEAD).
- Isolated `--target-dir` per run + full `<target>/debug/test` cache wipe before
  every mutant so stale MoonBit test artifacts can never cause false passes.
- Two-phase execution (`moon test --build-only` then `moon test`) cleanly
  distinguishing genuine test failures (`KILLED`) from `COMPILE_ERROR`,
  `ZERO_TESTS`, `SURVIVED`, and `TIMEOUT`.
- Byte-exact restoration via `read_bytes()` / `write_bytes()` inside `try/finally`
  plus `SIGINT` / `SIGTERM` / `atexit` signal guards (100% LF-preserving).

Zero external Python dependencies (Python 3 stdlib only).
"""

from __future__ import annotations

import argparse
import atexit
from dataclasses import dataclass
import fnmatch
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]

TOTAL_TESTS_RE = re.compile(
    r"Total tests:\s*(\d+),\s*passed:\s*(\d+),\s*failed:\s*(\d+)"
)
COMPILE_ERROR_RE = re.compile(
    r"Error:\s*\[\d+\]|failed to build|failed when checking project|moonc(?:\.exe)?\b",
    re.IGNORECASE,
)


@dataclass(frozen=True)
class MutantSpec:
    id: str
    subsystem: str
    rel_path: str
    description: str
    target: str
    replacement: str


MUTATIONS: tuple[MutantSpec, ...] = (
    MutantSpec(
        id="M01_seminaive_delta_window",
        subsystem="Semi-naive engine",
        rel_path="datalog/exec.mbt",
        description="Collapse Round >= 2 delta_win to empty (lo_excl == hi_incl)",
        target=(
            "        delta_win: {\n"
            "          lo_excl: prev_delta_ep - 1,\n"
            "          hi_incl: prev_delta_ep,\n"
            "          use_delta_tids: true,\n"
            "        },"
        ),
        replacement=(
            "        delta_win: {\n"
            "          lo_excl: prev_delta_ep,\n"
            "          hi_incl: prev_delta_ep,\n"
            "          use_delta_tids: true,\n"
            "        },"
        ),
    ),
    MutantSpec(
        id="M02_kleene_3vl_or_skip",
        subsystem="Kleene 3VL eval",
        rel_path="datalog/eval.mbt",
        description="Break Kleene 3VL `Skip || true == true` to return `Skip`",
        target=(
            "      } else if lv == val_skip {\n"
            "        let rv = eval_compiled_expr(r, regs, vt, custom_fns)\n"
            "        if rv == val_true {\n"
            "          val_true"
        ),
        replacement=(
            "      } else if lv == val_skip {\n"
            "        let rv = eval_compiled_expr(r, regs, vt, custom_fns)\n"
            "        if rv == val_true {\n"
            "          val_skip"
        ),
    ),
    MutantSpec(
        id="M03_dedup_cut_agg_rule",
        subsystem="Optimizer DedupCut",
        rel_path="datalog/plan.mbt",
        description="Violate DedupCut Iron Rule 2 by permitting Agg suffix truncation",
        target="      Agg(_) => false",
        replacement="      Agg(_) => true",
    ),
    MutantSpec(
        id="M04_probe_intersect_epoch",
        subsystem="Optimizer ProbeIntersectMin",
        rel_path="datalog/exec.mbt",
        description="Invert inner EpochWindow guard inside ProbeIntersectMin",
        target=(
            "      if tid_in >= 0 &&\n"
            "        win_in.matches(tbl_in.epochs.get(tid_in)) &&"
        ),
        replacement=(
            "      if tid_in >= 0 &&\n"
            "        !win_in.matches(tbl_in.epochs.get(tid_in)) &&"
        ),
    ),
    MutantSpec(
        id="M05_zonemap_dirty_page",
        subsystem="Optimizer ZoneMap",
        rel_path="datalog/table.mbt",
        description="Invalidate wrong page (+1) on lattice value overwrite",
        target="  self.zone_invalidate_page(self.key_arity, tid >> PAGE_SHIFT)",
        replacement="  self.zone_invalidate_page(self.key_arity, (tid >> PAGE_SHIFT) + 1)",
    ),
    MutantSpec(
        id="M06_remove_tid_hysteresis",
        subsystem="Storage shrink hysteresis",
        rel_path="datalog/table.mbt",
        description="Regress pk_slots 25% shrink hysteresis back to 3/8 (75% boundary thrash)",
        target="    while target_cap > 16 && self.len <= target_cap >> 2 {",
        replacement="    while target_cap > 16 && self.len < (target_cap >> 1) - (target_cap >> 3) {",
    ),
    MutantSpec(
        id="M07_narrowing_leq_guard",
        subsystem="Bounded Narrowing",
        rel_path="datalog/narrow.mbt",
        description="Invert `rhs <= old` descending guard in narrowing step",
        target=(
            "      if old_v == rhs_v ||\n"
            "        !lattice_leq_vid(lk, rhs_v, old_v, self.vt, self.custom_lattices) {"
        ),
        replacement=(
            "      if old_v == rhs_v ||\n"
            "        lattice_leq_vid(lk, rhs_v, old_v, self.vt, self.custom_lattices) {"
        ),
    ),
    MutantSpec(
        id="M08_widen_threshold_bsearch",
        subsystem="Threshold Widening",
        rel_path="datalog/value_ops.mbt",
        description="Change `<` to `<=` in bsearch_threshold_ge (misses exact threshold)",
        target="    if thresholds.unsafe_get(mid) < bound {",
        replacement="    if thresholds.unsafe_get(mid) <= bound {",
    ),
    MutantSpec(
        id="M09_provenance_gc_staged_roots",
        subsystem="Provenance GC",
        rel_path="datalog/provenance.mbt",
        description="Drop staged proof root marking during Mark-and-Compact GC",
        target=(
            "  if extra_staged is Some(sts) {\n"
            "    for st in sts {\n"
            "      for pid in st.proofs {\n"
            "        if pid >= 0 {\n"
            "          push_root(pid)\n"
            "        }\n"
            "      }\n"
            "    }\n"
            "  }"
        ),
        replacement=(
            "  if extra_staged is Some(sts) {\n"
            "    for st in sts {\n"
            "      for pid in st.proofs {\n"
            "        if pid >= 0 {\n"
            "          ignore(pid)\n"
            "        }\n"
            "      }\n"
            "    }\n"
            "  }"
        ),
    ),
    MutantSpec(
        id="M10_json_int64_trailing_zeros",
        subsystem="JSON RFC 8259 Int64",
        rel_path="datalog/json_codec.mbt",
        description="Drop `+ trailing_zeros` from effective exponent in exact Int64 decode",
        target="  let eff_exp = exp_val - frac_len + trailing_zeros",
        replacement="  let eff_exp = exp_val - frac_len",
    ),
    MutantSpec(
        id="M11_shred_coalesce_skiprule",
        subsystem="JSON ShredExpr::Coalesce",
        rel_path="datalog/json_shred.mbt",
        description="Fall back on SkipRule instead of aborting enclosing Coalesce",
        target="          SkipRule => return None",
        replacement="          SkipRule => cur_expr = None",
    ),
    MutantSpec(
        id="M12_fork_pk_slots_aliasing",
        subsystem="Engine::fork() isolation",
        rel_path="datalog/table.mbt",
        description="Alias pk_slots instead of deep-copying in Table::clone",
        target="    pk_slots: self.pk_slots.copy(),",
        replacement="    pk_slots: self.pk_slots,",
    ),
    MutantSpec(
        id="M13_e006_is_subset_polarity",
        subsystem="E006 Dual Polarity",
        rel_path="datalog/e006.mbt",
        description="Swap argument polarity of `is_subset(a, b)` in same-SCC E006 check",
        target="          if tones[0] == Discrete && tones[1] == Mono(SetUnion) {",
        replacement="          if tones[0] == Mono(SetUnion) && tones[1] == Discrete {",
    ),
    MutantSpec(
        id="M14_parse_int_expr_can_skip",
        subsystem="Kleene 3VL E006 Hazard",
        rel_path="datalog/builtins.mbt",
        description="Omit `parse_int` from `expr_can_skip`",
        target='    Call("flat_unwrap" | "iv_lo" | "iv_hi" | "parse_int", _, _) => true',
        replacement='    Call("flat_unwrap" | "iv_lo" | "iv_hi", _, _) => true',
    ),
    MutantSpec(
        id="M15_max_set_depth_off_by_one",
        subsystem="MAX_SET_DEPTH Guard",
        rel_path="datalog/value.mbt",
        description="Relax nested Set depth cap from `> MAX_SET_DEPTH` to `> MAX_SET_DEPTH + 1`",
        target="      if depth > MAX_SET_DEPTH {",
        replacement="      if depth > MAX_SET_DEPTH + 1 {",
    ),
    MutantSpec(
        id="M16_interval_mul_zero_inf",
        subsystem="Interval 64-bit arith",
        rel_path="datalog/arith.mbt",
        description="Break Interval `0 * +-inf == 0` law so `0 * +-inf` falls through to `+-inf`",
        target="    (Fin(0L), _) | (_, Fin(0L)) => Fin(0L)",
        replacement="    (Fin(0L), Fin(0L)) => Fin(0L)",
    ),
    MutantSpec(
        id="M17_pratt_add_mul_precedence",
        subsystem="Pratt parser",
        rel_path="datalog/parser.mbt",
        description="Raise `+` precedence from 4 to 5 (equal to `*`), breaking Pratt arithmetic precedence",
        target=(
            "      Plus => {\n"
            "        bop = Add\n"
            "        prec = 4\n"
            "      }"
        ),
        replacement=(
            "      Plus => {\n"
            "        bop = Add\n"
            "        prec = 5\n"
            "      }"
        ),
    ),
    MutantSpec(
        id="M18_set_tree_nodes_dag_guard",
        subsystem="Set DAG guard",
        rel_path="datalog/value.mbt",
        description="Ignore nested Set `set_tree_nodes` count so exponential shared Set DAGs bypass intern guard",
        target=(
            "        let child_nodes = if x.tag() == TAG_SET {\n"
            "          self.set_tree_nodes[x.payload()]\n"
            "        } else {\n"
            "          1\n"
            "        }"
        ),
        replacement=(
            "        let child_nodes = if x.tag() == TAG_SET {\n"
            "          1\n"
            "        } else {\n"
            "          1\n"
            "        }"
        ),
    ),
    MutantSpec(
        id="M19_strict_json_keys_lex_min",
        subsystem="JSON strict_keys order",
        rel_path="datalog/json_codec.mbt",
        description="Invert lexicographical-minimum scan in check_strict_json_keys to select largest unknown key",
        target="          if k.lexical_compare(cur) < 0 {",
        replacement="          if k.lexical_compare(cur) > 0 {",
    ),
    MutantSpec(
        id="M20_zonemap_page_skip_guard",
        subsystem="Optimizer ZoneMap",
        rel_path="datalog/exec.mbt",
        description="Invert ZoneMap whole-page skip guard in ScanTable so matching pages are skipped",
        target="            if !tbl.zone_page_excluded(page, zone_preds, regs, self.vt) {",
        replacement="            if tbl.zone_page_excluded(page, zone_preds, regs, self.vt) {",
    ),
)


# =============================================================================
# Pure Helpers (Unit-Tested Without Mutating Production Files)
# =============================================================================


def select_mutants(
    specs: tuple[MutantSpec, ...], pattern: str | None
) -> list[MutantSpec]:
    if not pattern:
        return list(specs)
    pat_low = pattern.lower()
    matched = [
        m
        for m in specs
        if pat_low in m.id.lower()
        or pat_low in m.subsystem.lower()
        or fnmatch.fnmatch(m.id.lower(), pat_low)
    ]
    return matched


def apply_unique_replacement(
    source_text: str, target: str, replacement: str, label: str
) -> str:
    count = source_text.count(target)
    if count != 1:
        raise ValueError(
            f"Mutant `{label}` expected target to match exactly 1 time, found {count}"
        )
    if target == replacement:
        raise ValueError(f"Mutant `{label}` has identical target and replacement")
    return source_text.replace(target, replacement, 1)


def parse_moon_test_totals(output: str) -> tuple[int, int, int, int]:
    """Return `(match_count, total, passed, failed)` across all `Total tests:` lines."""
    matches = TOTAL_TESTS_RE.findall(output)
    total = sum(int(t) for t, _, _ in matches)
    passed = sum(int(p) for _, p, _ in matches)
    failed = sum(int(f) for _, _, f in matches)
    return len(matches), total, passed, failed


def classify_mutant_run(
    build_rc: int,
    build_output: str,
    test_rc: int | None,
    test_output: str,
    timed_out: bool,
) -> tuple[str, dict[str, Any]]:
    """Classify two-phase mutation outcome strictly without false compile kills."""
    if timed_out:
        return "TIMEOUT", {"build_rc": build_rc, "test_rc": test_rc}
    if build_rc != 0:
        return "COMPILE_ERROR", {
            "build_rc": build_rc,
            "excerpt": build_output.strip()[-400:],
        }
    assert test_rc is not None
    mcount, total, passed, failed = parse_moon_test_totals(test_output)
    details: dict[str, Any] = {
        "build_rc": build_rc,
        "test_rc": test_rc,
        "summary_lines": mcount,
        "total": total,
        "passed": passed,
        "failed": failed,
    }
    if test_rc == 0:
        if mcount == 0 or total == 0:
            return "ZERO_TESTS", details
        if failed == 0:
            return "SURVIVED", details
        return "KILLED", details
    if failed > 0:
        return "KILLED", details
    if mcount == 0 or total == 0:
        if COMPILE_ERROR_RE.search(test_output):
            details["excerpt"] = test_output.strip()[-400:]
            return "COMPILE_ERROR", details
        details["note"] = "non-zero test exit (runtime crash/abort after clean build)"
        return "KILLED", details
    return "KILLED", details


# =============================================================================
# Process & Restoration Guardrails
# =============================================================================


class RestoreGuard:
    """Guarantees byte-exact file restoration & child termination on exceptions/signals."""

    def __init__(self) -> None:
        self._active_file: Path | None = None
        self._orig_bytes: bytes | None = None
        self._active_proc: subprocess.Popen[str] | None = None
        self._temp_dir: Path | None = None

    def set_temp_dir(self, td: Path) -> None:
        self._temp_dir = td

    def arm(self, path: Path, orig_bytes: bytes) -> None:
        self._active_file = path
        self._orig_bytes = orig_bytes

    def restore(self) -> None:
        if self._active_proc is not None and self._active_proc.poll() is None:
            try:
                self._active_proc.kill()
                self._active_proc.wait(timeout=5)
            except Exception:
                pass
            self._active_proc = None
        if self._active_file is not None and self._orig_bytes is not None:
            self._active_file.write_bytes(self._orig_bytes)
            if self._active_file.read_bytes() != self._orig_bytes:
                raise RuntimeError(
                    f"CRITICAL: byte-exact restore failed for {self._active_file}"
                )
            self._active_file = None
            self._orig_bytes = None

    def cleanup_temp(self) -> None:
        if self._temp_dir is not None and self._temp_dir.exists():
            shutil.rmtree(self._temp_dir, ignore_errors=True)
            self._temp_dir = None

    def run_cmd(
        self, cmd: list[str], cwd: Path, timeout_s: int
    ) -> tuple[int, str, bool]:
        proc = subprocess.Popen(
            cmd,
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        self._active_proc = proc
        try:
            out, _ = proc.communicate(timeout=timeout_s)
            return proc.returncode, out, False
        except subprocess.TimeoutExpired:
            proc.kill()
            out, _ = proc.communicate()
            return -1, out, True
        finally:
            self._active_proc = None


def _wipe_test_cache(target_dir: Path, target: str) -> None:
    cache_dir = target_dir / target / "debug" / "test"
    if cache_dir.exists():
        shutil.rmtree(cache_dir)


def _check_clean_worktree(repo_root: Path, rel_paths: set[str]) -> list[str]:
    proc = subprocess.run(
        ["git", "status", "--porcelain", "--", *sorted(rel_paths)],
        cwd=repo_root,
        capture_output=True,
        text=True,
        check=True,
    )
    return [line for line in proc.stdout.splitlines() if line.strip()]


def _format_summary_md(report: dict[str, Any]) -> str:
    status = "PASS" if report["passed"] else "FAIL"
    lines = [
        f"## Directed Mutation Verification ({status})",
        "",
        f"- **Target**: `{report['target']}`",
        f"- **Score**: **`{report['killed']}/{report['selected']}` KILLED** "
        f"(survived: `{report['survived']}`, compile_error: `{report['compile_error']}`, "
        f"zero_tests: `{report['zero_tests']}`, timeout: `{report['timeout']}`)",
        f"- **Total elapsed**: `{report['elapsed_s']}s`",
        "",
        "| ID | Subsystem | File | Status | Failed/Total | Time |",
        "| :--- | :--- | :--- | :---: | :---: | ---: |",
    ]
    for r in report["results"]:
        d = r.get("details", {})
        ft = f"{d.get('failed', '-')}/{d.get('total', '-')}"
        lines.append(
            f"| `{r['id']}` | {r['subsystem']} | `{r['rel_path']}` | **{r['status']}** | `{ft}` | `{r['elapsed_s']}s` |"
        )
    return "\n".join(lines) + "\n"


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="Declarative one-click directed mutation verifier for wehhew/latticelog."
    )
    ap.add_argument("--list", action="store_true", help="List all configured mutants and exit.")
    ap.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate target uniqueness for selected mutants without modifying files or running moon.",
    )
    ap.add_argument(
        "--filter",
        default=None,
        help="Substring or glob filter matching mutant ID or subsystem.",
    )
    ap.add_argument(
        "--target",
        default="wasm-gc",
        choices=("wasm-gc", "wasm", "js", "native"),
        help="MoonBit test backend target (default: wasm-gc).",
    )
    ap.add_argument(
        "--timeout",
        type=int,
        default=180,
        help="Per-command timeout in seconds (default: 180).",
    )
    ap.add_argument(
        "--skip-baseline",
        action="store_true",
        help="Skip unmutated baseline test pass (not recommended).",
    )
    ap.add_argument(
        "--allow-dirty",
        action="store_true",
        help="Allow running even when mutated target files have uncommitted git changes.",
    )
    ap.add_argument(
        "--json-out",
        type=Path,
        default=None,
        help="Write structured JSON report to this path.",
    )
    ap.add_argument(
        "--summary-out",
        type=Path,
        default=None,
        help="Append Markdown summary to this path (defaults to $GITHUB_STEP_SUMMARY when set).",
    )
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    selected = select_mutants(MUTATIONS, args.filter)
    if not selected:
        print(
            f"ERROR: --filter {args.filter!r} matched 0 mutants.", file=sys.stderr
        )
        return 2

    if args.list:
        for m in selected:
            print(f"{m.id:32s} | {m.subsystem:26s} | {m.rel_path} | {m.description}")
        print(f"Total: {len(selected)} mutant(s).")
        return 0

    # Pre-flight validation before touching disk
    for m in selected:
        full_path = REPO_ROOT / m.rel_path
        if not full_path.is_file():
            print(f"ERROR: missing target file `{m.rel_path}` for `{m.id}`", file=sys.stderr)
            return 2
        text = full_path.read_bytes().decode("utf-8")
        try:
            apply_unique_replacement(text, m.target, m.replacement, m.id)
        except ValueError as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 2

    if args.dry_run:
        print(
            f"[DRY-RUN PASS] {len(selected)}/{len(selected)} mutant targets uniquely matched in {REPO_ROOT}."
        )
        return 0

    if not args.allow_dirty:
        dirty = _check_clean_worktree(REPO_ROOT, {m.rel_path for m in selected})
        if dirty:
            print(
                "ERROR: uncommitted changes in mutation target files (commit/stash or pass --allow-dirty):",
                file=sys.stderr,
            )
            for line in dirty:
                print(f"  {line}", file=sys.stderr)
            return 2

    guard = RestoreGuard()
    iso_dir = Path(tempfile.mkdtemp(prefix="latticelog_mut_"))
    guard.set_temp_dir(iso_dir)

    def _emergency_cleanup(*_sig_args: Any) -> None:
        guard.restore()
        guard.cleanup_temp()
        if _sig_args:
            raise SystemExit(130)

    atexit.register(_emergency_cleanup)
    signal.signal(signal.SIGINT, _emergency_cleanup)
    if hasattr(signal, "SIGTERM"):
        signal.signal(signal.SIGTERM, _emergency_cleanup)
    if hasattr(signal, "SIGBREAK"):
        signal.signal(signal.SIGBREAK, _emergency_cleanup)

    t0 = time.perf_counter()
    results: list[dict[str, Any]] = []

    try:
        # Mandatory unmutated baseline check
        if not args.skip_baseline:
            print(f"[BASELINE] Running unmutated `moon test --target {args.target}` ...")
            _wipe_test_cache(iso_dir, args.target)
            b_rc, b_out, b_to = guard.run_cmd(
                ["moon", "test", "--target", args.target, "--target-dir", str(iso_dir)],
                cwd=REPO_ROOT,
                timeout_s=args.timeout,
            )
            mcount, total, passed, failed = parse_moon_test_totals(b_out)
            if b_to or b_rc != 0 or mcount == 0 or total == 0 or failed != 0:
                print(
                    f"ERROR: unmutated baseline FAILED (rc={b_rc}, timeout={b_to}, "
                    f"total={total}, passed={passed}, failed={failed})",
                    file=sys.stderr,
                )
                print(b_out[-800:], file=sys.stderr)
                return 2
            print(f"[BASELINE PASS] total={total}, passed={passed}, failed={failed}")

        # Execute each directed mutant with isolated wiped test cache
        for idx, m in enumerate(selected, start=1):
            mt0 = time.perf_counter()
            full_path = REPO_ROOT / m.rel_path
            orig_bytes = full_path.read_bytes()
            orig_text = orig_bytes.decode("utf-8")
            mut_text = apply_unique_replacement(orig_text, m.target, m.replacement, m.id)

            guard.arm(full_path, orig_bytes)
            try:
                full_path.write_bytes(mut_text.encode("utf-8"))
                _wipe_test_cache(iso_dir, args.target)

                build_rc, build_out, build_to = guard.run_cmd(
                    [
                        "moon",
                        "test",
                        "--target",
                        args.target,
                        "--target-dir",
                        str(iso_dir),
                        "--build-only",
                    ],
                    cwd=REPO_ROOT,
                    timeout_s=args.timeout,
                )
                test_rc: int | None = None
                test_out = ""
                test_to = False
                if not build_to and build_rc == 0:
                    test_rc, test_out, test_to = guard.run_cmd(
                        [
                            "moon",
                            "test",
                            "--target",
                            args.target,
                            "--target-dir",
                            str(iso_dir),
                        ],
                        cwd=REPO_ROOT,
                        timeout_s=args.timeout,
                    )
                status, details = classify_mutant_run(
                    build_rc, build_out, test_rc, test_out, build_to or test_to
                )
            finally:
                guard.restore()

            elapsed_m = round(time.perf_counter() - mt0, 2)
            print(
                f"[{idx:02d}/{len(selected):02d}] [{status:13s}] {m.id} "
                f"({m.subsystem}) failed={details.get('failed', '-')}/{details.get('total', '-')} "
                f"({elapsed_m}s)"
            )
            results.append(
                {
                    "id": m.id,
                    "subsystem": m.subsystem,
                    "rel_path": m.rel_path,
                    "description": m.description,
                    "status": status,
                    "elapsed_s": elapsed_m,
                    "details": details,
                }
            )
    finally:
        guard.restore()
        guard.cleanup_temp()

    counts = {
        "killed": sum(1 for r in results if r["status"] == "KILLED"),
        "survived": sum(1 for r in results if r["status"] == "SURVIVED"),
        "compile_error": sum(1 for r in results if r["status"] == "COMPILE_ERROR"),
        "zero_tests": sum(1 for r in results if r["status"] == "ZERO_TESTS"),
        "timeout": sum(1 for r in results if r["status"] == "TIMEOUT"),
    }
    passed_all = counts["killed"] == len(selected)
    report: dict[str, Any] = {
        "target": args.target,
        "selected": len(selected),
        "passed": passed_all,
        **counts,
        "elapsed_s": round(time.perf_counter() - t0, 2),
        "results": results,
    }

    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(
            json.dumps(report, indent=2) + "\n", encoding="utf-8", newline="\n"
        )

    summary_path = args.summary_out
    if summary_path is None and os.environ.get("GITHUB_STEP_SUMMARY"):
        summary_path = Path(os.environ["GITHUB_STEP_SUMMARY"])
    if summary_path is not None:
        with summary_path.open("a", encoding="utf-8", newline="\n") as fh:
            fh.write(_format_summary_md(report))

    tag = "PASS" if passed_all else "FAIL"
    print(
        f"[{tag}] Mutation verification: {counts['killed']}/{len(selected)} KILLED "
        f"(survived={counts['survived']}, compile_error={counts['compile_error']}, "
        f"zero_tests={counts['zero_tests']}, timeout={counts['timeout']}) "
        f"in {report['elapsed_s']}s"
    )
    return 0 if passed_all else 1


if __name__ == "__main__":
    raise SystemExit(main())
