"""Drift-guard tests for `AGENTS.md` and `agent-docs/*.md` maintenance guides."""

from __future__ import annotations

from pathlib import Path
import re
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
AGENT_DOCS_DIR = REPO_ROOT / "agent-docs"

MAX_LINES = 180
LINE_NUM_RE = re.compile(r"(?:#L\d+|\.mbt:\d+|\.py:\d+|\bline\s+\d+\b)", re.IGNORECASE)
HOST_PATH_RE = re.compile(r"(?:[A-Za-z]:[/\\]|/Users/|/home/|/tmp/)")
LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
BACKTICK_RE = re.compile(r"`([^`\n]+)`")
FENCE_RE = re.compile(r"```.*?```", re.DOTALL)

REPO_PREFIXES = (
    "datalog/",
    "test/",
    "tools/",
    "bindings/",
    "playground/",
    "scripts/",
    "tests/",
    "docs/",
    "editors/",
    ".github/",
    ".githooks/",
    "agent-docs/",
)
ROOT_FILES = frozenset(
    {"AGENTS.md", "CONTRIBUTING.md", "README.md", "README.zh-CN.md", "mkdocs.yml", "moon.work"}
)


def _agent_doc_paths() -> list[Path]:
    return [REPO_ROOT / "AGENTS.md", *sorted(AGENT_DOCS_DIR.glob("*.md"))]


class TestAgentMaintenanceDocs(unittest.TestCase):
    def test_hygiene_anti_drift_and_line_budgets(self) -> None:
        docs = _agent_doc_paths()
        self.assertGreater(len(docs), 1, "expected AGENTS.md and agent-docs/*.md")
        for doc in docs:
            rel = doc.relative_to(REPO_ROOT).as_posix()
            raw = doc.read_bytes()
            self.assertFalse(raw.startswith(b"\xef\xbb\xbf"), f"UTF-8 BOM in {rel}")
            self.assertNotIn(b"\r\n", raw, f"CRLF line ending in {rel}")
            text = raw.decode("utf-8")
            n_lines = len(text.splitlines())
            self.assertLessEqual(n_lines, MAX_LINES, f"{rel} has {n_lines} lines (> {MAX_LINES})")
            self.assertIsNone(LINE_NUM_RE.search(text), f"line-number citation in {rel}")
            self.assertIsNone(HOST_PATH_RE.search(text), f"host absolute path in {rel}")

    def test_markdown_links_and_backticked_paths_exist(self) -> None:
        root_resolved = REPO_ROOT.resolve()
        for doc in _agent_doc_paths():
            rel = doc.relative_to(REPO_ROOT).as_posix()
            prose = FENCE_RE.sub("", doc.read_text(encoding="utf-8"))
            for m in LINK_RE.finditer(prose):
                target = m.group(1).split("#", 1)[0].strip()
                if not target or target.startswith(("http://", "https://", "mailto:")):
                    continue
                resolved = (doc.parent / target).resolve()
                self.assertTrue(
                    resolved.is_relative_to(root_resolved),
                    f"link escapes repository in {rel}: {target}",
                )
                self.assertTrue(resolved.exists(), f"broken link in {rel}: {target}")
            for m in BACKTICK_RE.finditer(prose):
                tok = m.group(1).strip()
                if tok in ROOT_FILES:
                    self.assertTrue((REPO_ROOT / tok).exists(), f"missing path in {rel}: {tok}")
                elif (
                    tok.startswith(REPO_PREFIXES)
                    and not any(ch in tok for ch in ("*", "<", ">", "{", "}", " "))
                    and not tok.rstrip("/").endswith(("/dist", "/node_modules", "/_build"))
                ):
                    self.assertTrue(
                        (REPO_ROOT / tok.rstrip("/")).exists(),
                        f"missing backticked path in {rel}: {tok}",
                    )

    def test_handbook_file_coverage_is_complete(self) -> None:
        handbook_text = "\n".join(
            p.read_text(encoding="utf-8") for p in sorted(AGENT_DOCS_DIR.glob("*.md"))
        )
        bindings_dir = REPO_ROOT / "bindings"
        expected_bindings = (
            [
                f"bindings/{d.name}/"
                for d in sorted(bindings_dir.iterdir())
                if d.is_dir()
                and ((d / "package.json").exists() or (d / "bridge" / "moon.mod").exists())
            ]
            if bindings_dir.is_dir()
            else []
        )
        expected_playground = (
            ["playground/"] if (REPO_ROOT / "playground" / "moon.mod").exists() else []
        )
        expected = [
            *(
                f"datalog/{p.name}"
                for p in sorted((REPO_ROOT / "datalog").glob("*.mbt"))
                if not p.name.endswith(("_wbtest.mbt", "_test.mbt"))
            ),
            *(
                f"datalog/lattice/{p.name}"
                for p in sorted((REPO_ROOT / "datalog" / "lattice").glob("*.mbt"))
                if not p.name.endswith(("_wbtest.mbt", "_test.mbt"))
            ),
            *(
                f"scripts/{p.name}"
                for p in sorted((REPO_ROOT / "scripts").iterdir())
                if p.is_file() and p.suffix in (".py", ".mjs")
            ),
            *(f"tests/{p.name}" for p in sorted((REPO_ROOT / "tests").glob("test_*.py"))),
            *(
                f"tools/{d.name}/"
                for d in sorted((REPO_ROOT / "tools").iterdir())
                if d.is_dir() and (d / "moon.mod").exists()
            ),
            *expected_bindings,
            *expected_playground,
            *(f"docs/{p.name}" for p in sorted((REPO_ROOT / "docs").glob("*.md"))),
        ]
        missing = [item for item in expected if item not in handbook_text]
        self.assertEqual(missing, [], f"files/modules missing from agent-docs/: {missing}")

    def test_layer_ranks_match_ci_self_audit(self) -> None:
        scripts_dir = str(REPO_ROOT / "scripts")
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        import ci_self_audit  # type: ignore[import-not-found]

        text = (AGENT_DOCS_DIR / "06-tooling-ci-and-docs.md").read_text(encoding="utf-8")
        section = text.split("### Kernel `FILE_LAYER_RANKS`", 1)[1].split("### ", 1)[0]
        documented: dict[str, int] = {}
        for line in section.splitlines():
            m = re.match(r"^\|\s*`(\d+)`\s*\|([^|]+)\|", line)
            if m:
                rank = int(m.group(1))
                for fname in re.findall(r"`([a-z0-9_]+\.mbt)`", m.group(2)):
                    documented[fname] = rank
        self.assertEqual(documented, ci_self_audit.FILE_LAYER_RANKS)


if __name__ == "__main__":
    unittest.main()
