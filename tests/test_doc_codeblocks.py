#!/usr/bin/env python3
"""Pure-Python unit tests for `scripts/check_doc_codeblocks.py` extraction & directives."""

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import check_doc_codeblocks  # noqa: E402


class DocCodeblocksParserTests(unittest.TestCase):
    def test_extracts_pass_expect_error_and_skip_directives(self) -> None:
        md = """\
# Sample Doc

```datalog
rel Edge(u: Str, v: Str).
```

<!-- doc-test: expect-error=E006 -->
```dl
lat Bad(k: Str; v: Max<Int>).
```

<!-- doc-test: expect-error=E004,E006 -->

```datalog
rel Foo(x: Int).
```

<!-- doc-test: skip reason="fragment" -->
```datalog
A(x) :- B(x).
```

```moonbit
// ignored non-datalog block
let x = 1
```
"""
        blocks = check_doc_codeblocks.extract_codeblocks_from_text("docs/sample.md", md)
        self.assertEqual(len(blocks), 4)

        self.assertEqual(blocks[0].mode, "pass")
        self.assertEqual(blocks[0].lang, "datalog")
        self.assertEqual(blocks[0].expected_errors, ())
        self.assertIn("rel Edge", blocks[0].code)

        self.assertEqual(blocks[1].mode, "expect-error")
        self.assertEqual(blocks[1].lang, "dl")
        self.assertEqual(blocks[1].expected_errors, ("E006",))

        self.assertEqual(blocks[2].mode, "expect-error")
        self.assertEqual(blocks[2].expected_errors, ("E004", "E006"))

        self.assertEqual(blocks[3].mode, "skip")
        self.assertEqual(blocks[3].expected_errors, ())

    def test_rejects_malformed_directive_and_unclosed_fence(self) -> None:
        with self.assertRaises(ValueError):
            check_doc_codeblocks.parse_directive_line("<!-- doc-test: bogus=123 -->")
        with self.assertRaises(ValueError):
            check_doc_codeblocks.extract_codeblocks_from_text(
                "docs/broken.md", "```datalog\nrel A(x: Int).\n"
            )

    def test_discover_and_collect_from_fixture_tree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "docs" / "zh").mkdir(parents=True)
            (root / "docs" / "01.md").write_text(
                "```datalog\nrel A(x: Int).\n```\n", encoding="utf-8", newline="\n"
            )
            (root / "docs" / "zh" / "01.md").write_text(
                "<!-- doc-test: skip -->\n```dl\nA(1).\n```\n", encoding="utf-8", newline="\n"
            )
            blocks = check_doc_codeblocks.collect_doc_codeblocks(root)
            self.assertEqual([b.file for b in blocks], ["docs/01.md", "docs/zh/01.md"])
            self.assertEqual([b.mode for b in blocks], ["pass", "skip"])


if __name__ == "__main__":
    unittest.main()
