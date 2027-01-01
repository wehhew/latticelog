#!/usr/bin/env python3
"""PR-level docs-drift gate and SOP v2.2 Risk Tier auto-classifier.

Inspects `git diff <base-ref>...<head-ref>` (or an injected diff/file list for
unit tests) and outputs:
1. SOP v2.2 Risk Tier (`Tier 0` / `Tier 1` / `Tier 2`, monotonic ratchet):
   - Tier 2: touches production `datalog/*.mbt` (non-`*_wbtest.mbt`),
     `datalog/lattice/*.mbt` (non-`*_wbtest.mbt`), `*/moon.mod`, `*/moon.pkg`,
     `bindings/js/package.json` `exports`, `.github/workflows/`,
     `scripts/check_*.py`, `scripts/ci_self_audit.py`; OR `.mbti` contains `-`
     removals/edits; OR >= 5 production `.mbt`/`.ts` files changed; OR
     production changes with total LOC churn > 500.
   - Tier 1: touches `playground/`, `bindings/js/`, `bindings/wasm-universal/`,
     `wit/`, `tools/*`, `scripts/`, or `.mbti` additive-only `+` lines.
   - Tier 0: docs and/or tests only.
2. Contract-docs hard gate (when `--strict-contract-docs` is enabled):
   - If any public contract file changed (`datalog/*.mbti`,
     `datalog/lattice/*.mbti`, `bindings/js/bridge/pkg.generated.mbti`,
     `bindings/wasm-universal/pkg.generated.mbti`,
     `bindings/wasm-universal/abi.mbt`, `wit/latticelog.wit`,
     `datalog/builtins.mbt`, or `bindings/js/package.json` `exports` block)
     with ZERO documentation updates and without the `docs-not-needed` label,
     exits with code 1.
3. Production-code soft reminder (never false-blocks ordinary bugfixes):
   - If non-contract production code changed with ZERO documentation updates,
     writes a `Docs Sync Reminder` checklist to stdout / `--summary-out` and
     exits 0.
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

_DOC_EXACT = frozenset(
    {
        "README.md",
        "README.zh-CN.md",
        "CHANGELOG.md",
        "CONTRIBUTING.md",
        "AGENTS.md",
        "datalog/README.md",
        "datalog/lattice/README.md",
        "bindings/js/README.md",
    }
)


def is_doc_file(rel: str) -> bool:
    p = rel.replace("\\", "/")
    if p in _DOC_EXACT:
        return True
    if p.startswith(("docs/", "agent-docs/")):
        return True
    if p.endswith(".md") and (p.startswith("bindings/") or p.startswith("playground/") or p.startswith("tools/")):
        return True
    return False


def is_test_only_file(rel: str) -> bool:
    p = rel.replace("\\", "/")
    if p.startswith(("test/", "tests/", "bindings/js/test/", "bindings/js/tests/")):
        return True
    if p.endswith(("_wbtest.mbt", "_test.mbt", ".test.mjs", ".test.js", ".test.ts")):
        return True
    if p.startswith("bindings/js/templates/") and p.endswith("/test.mjs"):
        return True
    return False


def is_prod_mbt_or_ts(rel: str) -> bool:
    p = rel.replace("\\", "/")
    if is_test_only_file(p):
        return False
    return p.endswith((".mbt", ".ts", ".tsx"))


def is_contract_mbti(rel: str) -> bool:
    p = rel.replace("\\", "/")
    return p in (
        "datalog/pkg.generated.mbti",
        "datalog/lattice/pkg.generated.mbti",
        "bindings/js/bridge/pkg.generated.mbti",
        "bindings/wasm-universal/pkg.generated.mbti",
    )


def _diff_has_mbti_removal(diff_text: str) -> bool:
    for line in diff_text.splitlines():
        if line.startswith("---") or line.startswith("+++") or line.startswith("@@"):
            continue
        if line.startswith("-"):
            return True
    return False


def _diff_has_mbti_addition(diff_text: str) -> bool:
    for line in diff_text.splitlines():
        if line.startswith("---") or line.startswith("+++") or line.startswith("@@"):
            continue
        if line.startswith("+"):
            return True
    return False


def _package_json_exports_changed(base_text: str | None, head_text: str | None) -> bool:
    if base_text is None and head_text is None:
        return False
    try:
        base_obj = json.loads(base_text) if base_text else {}
        head_obj = json.loads(head_text) if head_text else {}
    except json.JSONDecodeError:
        return True
    return base_obj.get("exports") != head_obj.get("exports")


@dataclass(frozen=True)
class GovernanceResult:
    risk_tier: int
    tier_reasons: tuple[str, ...]
    changed_files: tuple[str, ...]
    doc_files: tuple[str, ...]
    contract_triggers: tuple[str, ...]
    prod_code_files: tuple[str, ...]
    total_loc_churn: int
    has_docs_not_needed_label: bool
    hard_block: bool
    soft_reminder: bool


def evaluate_governance(
    changed_files: list[str],
    *,
    labels: list[str] | None = None,
    mbti_diffs: dict[str, str] | None = None,
    pkg_json_pair: tuple[str | None, str | None] | None = None,
    total_loc_churn: int = 0,
    strict_contract_docs: bool = True,
) -> GovernanceResult:
    norm_files = sorted({f.replace("\\", "/") for f in changed_files if f.strip()})
    label_set = {lb.strip().lower() for lb in (labels or []) if lb.strip()}
    has_skip_label = "docs-not-needed" in label_set
    mbti_diffs = mbti_diffs or {}

    doc_files = [f for f in norm_files if is_doc_file(f)]
    prod_mbt_ts = [f for f in norm_files if is_prod_mbt_or_ts(f)]

    # Detect bindings/js/package.json `exports` diff
    exports_changed = False
    if "bindings/js/package.json" in norm_files:
        if pkg_json_pair is not None:
            exports_changed = _package_json_exports_changed(pkg_json_pair[0], pkg_json_pair[1])
        else:
            exports_changed = True

    tier2_reasons: list[str] = []
    tier1_reasons: list[str] = []
    contract_triggers: list[str] = []
    prod_code_files: list[str] = []

    for f in norm_files:
        # Contract triggers
        if is_contract_mbti(f):
            contract_triggers.append(f)
            dtxt = mbti_diffs.get(f, "")
            if _diff_has_mbti_removal(dtxt):
                tier2_reasons.append(f"{f} contains '-' removal/edit lines")
            elif _diff_has_mbti_addition(dtxt) or not dtxt:
                tier1_reasons.append(f"{f} additive signature update")
        elif f in (
            "datalog/builtins.mbt",
            "bindings/wasm-universal/abi.mbt",
            "wit/latticelog.wit",
        ):
            contract_triggers.append(f)

        # Tier 2 file triggers
        if (
            (f.startswith("datalog/") and f.endswith(".mbt") and not is_test_only_file(f))
            or f.endswith("/moon.mod")
            or f == "moon.mod"
            or f.endswith("/moon.pkg")
            or f == "moon.pkg"
            or f.startswith(".github/workflows/")
            or re.fullmatch(r"scripts/check_[^/]+\.py", f) is not None
            or f == "scripts/ci_self_audit.py"
        ):
            tier2_reasons.append(f"touches Tier 2 path `{f}`")

        # Tier 1 file triggers
        if f.startswith(
            (
                "playground/",
                "bindings/js/",
                "bindings/wasm-universal/",
                "wit/",
                "tools/",
                "scripts/",
            )
        ):
            if not is_doc_file(f) and not is_test_only_file(f):
                tier1_reasons.append(f"touches Tier 1 surface `{f}`")

        # Production code (for soft docs reminder)
        if (
            not is_doc_file(f)
            and not is_test_only_file(f)
            and not f.startswith(".github/")
            and f != ".gitignore"
        ):
            prod_code_files.append(f)

    if exports_changed:
        contract_triggers.append("bindings/js/package.json#exports")
        tier2_reasons.append("modifies `bindings/js/package.json` `exports`")

    if len(prod_mbt_ts) >= 5:
        tier2_reasons.append(f"touches {len(prod_mbt_ts)} production .mbt/.ts files (>= 5)")

    if prod_code_files and total_loc_churn > 500:
        tier2_reasons.append(f"production change with total LOC churn {total_loc_churn} > 500")

    if tier2_reasons:
        risk_tier = 2
        reasons = tuple(dict.fromkeys(tier2_reasons))
    elif tier1_reasons:
        risk_tier = 1
        reasons = tuple(dict.fromkeys(tier1_reasons))
    else:
        risk_tier = 0
        reasons = ("docs and/or tests only",)

    hard_block = bool(
        strict_contract_docs and contract_triggers and not doc_files and not has_skip_label
    )
    soft_reminder = bool(
        not hard_block and prod_code_files and not doc_files and not has_skip_label
    )

    return GovernanceResult(
        risk_tier=risk_tier,
        tier_reasons=reasons,
        changed_files=tuple(norm_files),
        doc_files=tuple(doc_files),
        contract_triggers=tuple(dict.fromkeys(contract_triggers)),
        prod_code_files=tuple(prod_code_files),
        total_loc_churn=total_loc_churn,
        has_docs_not_needed_label=has_skip_label,
        hard_block=hard_block,
        soft_reminder=soft_reminder,
    )


def _git_run(repo_root: Path, args: list[str], *, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args],
        cwd=repo_root,
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=check,
    )


def _git_show_optional(repo_root: Path, ref: str, rel_path: str) -> str | None:
    proc = _git_run(repo_root, ["show", f"{ref}:{rel_path}"], check=False)
    return proc.stdout if proc.returncode == 0 else None


def collect_git_diff_inputs(
    repo_root: Path, base_ref: str, head_ref: str
) -> tuple[list[str], dict[str, str], tuple[str | None, str | None] | None, int]:
    range_spec = f"{base_ref}...{head_ref}"
    names_out = _git_run(repo_root, ["diff", "--name-only", range_spec]).stdout
    changed = [line.strip() for line in names_out.splitlines() if line.strip()]

    numstat_out = _git_run(repo_root, ["diff", "--numstat", range_spec]).stdout
    added_total = 0
    deleted_total = 0
    for line in numstat_out.splitlines():
        parts = line.split("\t")
        if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
            added_total += int(parts[0])
            deleted_total += int(parts[1])
    total_loc_churn = added_total + deleted_total

    mbti_diffs: dict[str, str] = {}
    for f in changed:
        if is_contract_mbti(f):
            mbti_diffs[f] = _git_run(repo_root, ["diff", "-U0", range_spec, "--", f]).stdout

    pkg_pair: tuple[str | None, str | None] | None = None
    if "bindings/js/package.json" in changed:
        merge_base = _git_run(repo_root, ["merge-base", base_ref, head_ref]).stdout.strip()
        pkg_pair = (
            _git_show_optional(repo_root, merge_base, "bindings/js/package.json"),
            _git_show_optional(repo_root, head_ref, "bindings/js/package.json"),
        )

    return changed, mbti_diffs, pkg_pair, total_loc_churn


def render_summary_markdown(res: GovernanceResult) -> str:
    status = "BLOCKED (missing contract docs)" if res.hard_block else (
        "PASS (with Docs Sync Reminder)" if res.soft_reminder else "PASS"
    )
    lines = [
        f"## SOP v2.2 PR Governance: `Tier {res.risk_tier}` — {status}",
        "",
        f"- **Changed files**: {len(res.changed_files)} (docs: {len(res.doc_files)}, prod: {len(res.prod_code_files)}, total LOC churn: {res.total_loc_churn})",
        f"- **Risk Tier rationale**: {'; '.join(res.tier_reasons[:6])}",
    ]
    if res.contract_triggers:
        lines.append(f"- **Public contract triggers**: {', '.join(f'`{c}`' for c in res.contract_triggers)}")
    if res.has_docs_not_needed_label:
        lines.append("- **Label override**: `docs-not-needed` active")
    if res.hard_block:
        lines.extend(
            [
                "",
                "### Blocking Docs-Drift Failure",
                "Public contract files changed with **0 documentation updates** and without the `docs-not-needed` label.",
                "Update the relevant README / `docs/` / `docs/zh/` / `CHANGELOG.md` page, or add the `docs-not-needed` label with justification.",
            ]
        )
    elif res.soft_reminder:
        lines.extend(
            [
                "",
                "### Docs Sync Reminder",
                "Production code changed without any doc edits (non-blocking). Confirm whether user-facing docs or `agent-docs/` need an update:",
            ]
        )
        for f in res.prod_code_files[:10]:
            lines.append(f"- `{f}`")
    lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="SOP v2.2 PR governance & docs-drift gate.")
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT)
    parser.add_argument("--base-ref", required=True, help="Base git ref (e.g. origin/dev).")
    parser.add_argument("--head-ref", default="HEAD", help="Head git ref (default: HEAD).")
    parser.add_argument(
        "--labels-json",
        default="[]",
        help="JSON array of PR label names.",
    )
    parser.add_argument(
        "--summary-out",
        type=Path,
        default=None,
        help="Optional Markdown summary output path (e.g. $GITHUB_STEP_SUMMARY).",
    )
    parser.add_argument(
        "--strict-contract-docs",
        action="store_true",
        help="Exit non-zero when public contract files change without docs or `docs-not-needed`.",
    )
    args = parser.parse_args(argv)

    labels = json.loads(args.labels_json or "[]")
    if not isinstance(labels, list):
        raise SystemExit("--labels-json must decode to a JSON array")

    root = args.repo_root.resolve()
    changed, mbti_diffs, pkg_pair, churn = collect_git_diff_inputs(
        root, args.base_ref, args.head_ref
    )
    res = evaluate_governance(
        changed,
        labels=[str(x) for x in labels],
        mbti_diffs=mbti_diffs,
        pkg_json_pair=pkg_pair,
        total_loc_churn=churn,
        strict_contract_docs=args.strict_contract_docs,
    )
    md = render_summary_markdown(res)
    print(md)
    if args.summary_out:
        args.summary_out.parent.mkdir(parents=True, exist_ok=True)
        with args.summary_out.open("a", encoding="utf-8", newline="\n") as fh:
            fh.write(md)

    return 1 if res.hard_block else 0


if __name__ == "__main__":
    raise SystemExit(main())
