"""Unit tests for `scripts/verify_mutations.py` and `.github/workflows/verify-mutations.yml`."""

from __future__ import annotations

from pathlib import Path
import os
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import scripts.verify_mutations as vm  # noqa: E402


class TestVerifyMutationsCatalogAndLogic(unittest.TestCase):
    def test_catalog_integrity_and_unique_live_targets(self) -> None:
        self.assertGreaterEqual(len(vm.MUTATIONS), 20)
        ids = [m.id for m in vm.MUTATIONS]
        self.assertEqual(len(ids), len(set(ids)), "duplicate mutant IDs")
        for expected_prefix in ("M16_", "M17_", "M18_", "M19_", "M20_"):
            self.assertTrue(
                any(mid.startswith(expected_prefix) for mid in ids),
                f"missing required mutant prefix {expected_prefix}",
            )
        for m in vm.MUTATIONS:
            full_path = REPO_ROOT / m.rel_path
            self.assertTrue(full_path.is_file(), f"missing file {m.rel_path}")
            text = full_path.read_bytes().decode("utf-8")
            mutated = vm.apply_unique_replacement(text, m.target, m.replacement, m.id)
            self.assertNotEqual(mutated, text)

    def test_dry_run_cli_and_empty_filter_exit_code(self) -> None:
        self.assertEqual(vm.main(["--dry-run"]), 0)
        self.assertEqual(vm.main(["--list"]), 0)
        self.assertEqual(vm.main(["--filter", "NONEXISTENT_MUTANT_XYZ"]), 2)

    def test_parse_moon_test_totals_handles_multi_pkg_and_skipped(self) -> None:
        out = (
            "Total tests: 86, passed: 86, failed: 0.\n"
            "Total tests: 73, passed: 71, failed: 2, skipped: 0.\n"
        )
        mcount, total, passed, failed = vm.parse_moon_test_totals(out)
        self.assertEqual((mcount, total, passed, failed), (2, 159, 157, 2))

    def test_classify_mutant_run_all_outcomes(self) -> None:
        # Phase A compile error must NEVER be miscounted as KILLED
        st, _ = vm.classify_mutant_run(1, "Error: [4021] type mismatch", None, "", False)
        self.assertEqual(st, "COMPILE_ERROR")

        # Phase B genuine test failure -> KILLED
        st, det = vm.classify_mutant_run(
            0, "", 1, "Total tests: 159, passed: 156, failed: 3.\n", False
        )
        self.assertEqual(st, "KILLED")
        self.assertEqual(det["failed"], 3)

        # Phase B all green -> SURVIVED
        st, _ = vm.classify_mutant_run(
            0, "", 0, "Total tests: 159, passed: 159, failed: 0.\n", False
        )
        self.assertEqual(st, "SURVIVED")

        # Phase B stale cache 0 tests -> ZERO_TESTS
        st, _ = vm.classify_mutant_run(
            0, "", 0, "Total tests: 0, passed: 0, failed: 0.\n", False
        )
        self.assertEqual(st, "ZERO_TESTS")

        # Timeout -> TIMEOUT
        st, _ = vm.classify_mutant_run(0, "", -1, "", True)
        self.assertEqual(st, "TIMEOUT")

        # Runtime trap after clean Phase A build (no compiler errors) -> KILLED
        st, _ = vm.classify_mutant_run(0, "", 2, "wasm trap: unreachable\n", False)
        self.assertEqual(st, "KILLED")

    def test_restore_guard_preserves_lf_bytes_even_on_exception(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "sample.mbt"
            orig = b"fn f() -> Bool {\n  true\n}\n"
            p.write_bytes(orig)
            guard = vm.RestoreGuard()
            guard.arm(p, orig)
            try:
                p.write_bytes(b"fn f() -> Bool {\n  false\n}\n")
                raise RuntimeError("simulated failure")
            except RuntimeError:
                pass
            finally:
                guard.restore()
            self.assertEqual(p.read_bytes(), orig)
            self.assertNotIn(b"\r\n", p.read_bytes())

    def test_workflow_is_strictly_workflow_dispatch_only(self) -> None:
        try:
            import yaml
        except ModuleNotFoundError:
            if os.environ.get("CI", "").lower() == "true":
                raise
            self.skipTest(
                "PyYAML not installed; run: python3 -m pip install -r requirements-dev.txt"
            )
        wf_path = REPO_ROOT / ".github" / "workflows" / "verify-mutations.yml"
        self.assertTrue(wf_path.is_file())
        raw = wf_path.read_text(encoding="utf-8")
        data = yaml.safe_load(raw)
        # PyYAML parses bare `on` as boolean True
        triggers = data.get("on", data.get(True))
        self.assertIsInstance(triggers, dict)
        self.assertEqual(set(triggers.keys()), {"workflow_dispatch"})
        # Inputs must be passed via env:, never interpolated directly in `run:`
        job = data["jobs"]["verify-mutations"]
        for step in job["steps"]:
            if "run" in step:
                self.assertNotIn("${{ inputs.", step["run"])


if __name__ == "__main__":
    unittest.main()
