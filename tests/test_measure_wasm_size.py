#!/usr/bin/env python3
"""Unit tests for `scripts/measure_wasm_size.py` budget enforcement."""

from __future__ import annotations

from pathlib import Path
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import measure_wasm_size  # noqa: E402


class MeasureWasmSizeBudgetTests(unittest.TestCase):
    def test_budget_passes_when_within_limits_or_unset(self) -> None:
        sample = {
            "probe_with_typed:wasm-gc": {
                "raw_bytes": 473928,
                "raw_kb_dec": 473.9,
                "gzip_bytes": 182165,
                "gzip_kb_dec": 182.2,
            }
        }
        self.assertEqual(measure_wasm_size.check_wasm_gc_budgets(sample), [])
        self.assertEqual(
            measure_wasm_size.check_wasm_gc_budgets(sample, max_raw_kb=550.0, max_gz_kb=200.0),
            [],
        )

    def test_budget_fails_with_exact_delta_when_exceeded(self) -> None:
        sample = {
            "probe_with_typed:wasm-gc": {
                "raw_bytes": 560500,
                "raw_kb_dec": 560.5,
                "gzip_bytes": 212400,
                "gzip_kb_dec": 212.4,
            }
        }
        errs = measure_wasm_size.check_wasm_gc_budgets(sample, max_raw_kb=550.0, max_gz_kb=200.0)
        self.assertEqual(len(errs), 2)
        self.assertIn("+10.5 KB", errs[0])
        self.assertIn("+12.4 KB", errs[1])


if __name__ == "__main__":
    unittest.main()
