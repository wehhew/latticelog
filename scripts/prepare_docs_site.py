#!/usr/bin/env python3
"""Assemble the full bilingual (English + 简体中文) MkDocs Material site into `_build/docs_src/`.

Keeps `README.md`, `README.zh-CN.md`, `datalog/README.md`, `datalog/lattice/README.md`,
`docs/01..08`, `docs/zh/*`, `CONTRIBUTING.md`, and frozen `.mbti` files as the single
source of truth without committing duplicate Markdown copies.
"""

from __future__ import annotations

import argparse
import posixpath
from pathlib import Path
import shutil

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUT = REPO_ROOT / "_build" / "docs_src"
GITHUB_BLOB_MAIN = "https://github.com/wehhew/latticelog/blob/main"
GITHUB_TREE_MAIN = "https://github.com/wehhew/latticelog/tree/main"

GUIDE_FILES: tuple[str, ...] = (
    "01-getting-started.md",
    "02-dsl-and-lattices.md",
    "03-e006-and-diagnostics.md",
    "04-provenance-json-rowview.md",
    "05-cookbook.md",
    "06-architecture-and-budgets.md",
    "07-ecosystem-overview.md",
    "08-glossary-and-cheatsheet.md",
)


def _read(rel: str) -> str:
    return (REPO_ROOT / rel).read_text(encoding="utf-8")


def _write(dest: Path, text: str) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    normalized = text.replace("\r\n", "\n")
    if not normalized.endswith("\n"):
        normalized += "\n"
    dest.write_text(normalized, encoding="utf-8", newline="\n")


def _rel_link(from_page: str, to_page: str) -> str:
    from_dir = posixpath.dirname(from_page) or "."
    return posixpath.relpath(to_page, from_dir)


def _inject_lang_bar(text: str, *, current_lang: str, peer_rel_link: str) -> str:
    bar = (
        f"**English** | [简体中文]({peer_rel_link})"
        if current_lang == "en"
        else f"[English]({peer_rel_link}) | **简体中文**"
    )
    lines = text.replace("\r\n", "\n").split("\n")
    if lines and lines[0].startswith("# "):
        return "\n".join([lines[0], "", bar, *lines[1:]])
    return "\n".join([bar, "", *lines])


def _rewrite_root_en(text: str) -> str:
    out = text
    out = out.replace("[简体中文](README.zh-CN.md)", "[简体中文](zh/index.md)")
    out = out.replace("](docs/zh/datalog-reference.md)", "](zh/reference/datalog.md)")
    out = out.replace("](docs/zh/lattice-reference.md)", "](zh/reference/lattice.md)")
    out = out.replace("](docs/zh/contributing.md)", "](zh/contributing.md)")
    out = out.replace("](docs/zh/", "](zh/guides/")
    out = out.replace("](docs/", "](guides/")
    out = out.replace("](datalog/README.md)", "](reference/datalog.md)")
    out = out.replace("](datalog/lattice/README.md)", "](reference/lattice.md)")
    out = out.replace("](LICENSE)", f"]({GITHUB_BLOB_MAIN}/LICENSE)")
    out = out.replace("](CHANGELOG.md)", f"]({GITHUB_BLOB_MAIN}/CHANGELOG.md)")
    return out


def _rewrite_root_zh(text: str) -> str:
    out = text
    out = out.replace("[English](README.md)", "[English](../index.md)")
    out = out.replace("](docs/zh/datalog-reference.md)", "](reference/datalog.md)")
    out = out.replace("](docs/zh/lattice-reference.md)", "](reference/lattice.md)")
    out = out.replace("](docs/zh/contributing.md)", "](contributing.md)")
    out = out.replace("](docs/zh/", "](guides/")
    out = out.replace("](docs/", "](../guides/")
    out = out.replace("](datalog/README.md)", "](../reference/datalog.md)")
    out = out.replace("](datalog/lattice/README.md)", "](../reference/lattice.md)")
    out = out.replace("](LICENSE)", f"]({GITHUB_BLOB_MAIN}/LICENSE)")
    out = out.replace("](CHANGELOG.md)", f"]({GITHUB_BLOB_MAIN}/CHANGELOG.md)")
    return out


def _rewrite_guide_en(text: str) -> str:
    return text.replace("](../datalog/README.md)", "](../reference/datalog.md)")


def _rewrite_guide_zh(text: str) -> str:
    out = text
    out = out.replace("](datalog-reference.md)", "](../reference/datalog.md)")
    out = out.replace("](lattice-reference.md)", "](../reference/lattice.md)")
    out = out.replace("](contributing.md)", "](../contributing.md)")
    out = out.replace("](../datalog/README.md)", "](../reference/datalog.md)")
    out = out.replace("](../../datalog/README.md)", "](../reference/datalog.md)")
    return out


def _rewrite_datalog_en(text: str) -> str:
    out = text
    out = out.replace(f"]({GITHUB_BLOB_MAIN}/docs/", "](../guides/")
    out = out.replace(
        f"]({GITHUB_BLOB_MAIN}/datalog/lattice/README.md)",
        "](lattice.md)",
    )
    out = out.replace("](LICENSE)", f"]({GITHUB_BLOB_MAIN}/LICENSE)")
    return out


def _rewrite_datalog_zh(text: str) -> str:
    out = text
    for name in GUIDE_FILES:
        out = out.replace(f"]({name})", f"](../guides/{name})")
    out = out.replace("](lattice-reference.md)", "](lattice.md)")
    out = out.replace("](contributing.md)", "](../contributing.md)")
    out = out.replace("](LICENSE)", f"]({GITHUB_BLOB_MAIN}/LICENSE)")
    return out


def _rewrite_lattice_en(text: str) -> str:
    out = text
    out = out.replace(f"]({GITHUB_BLOB_MAIN}/datalog/README.md)", "](datalog.md)")
    out = out.replace(f"]({GITHUB_BLOB_MAIN}/docs/", "](../guides/")
    return out


def _rewrite_lattice_zh(text: str) -> str:
    out = text
    for name in GUIDE_FILES:
        out = out.replace(f"]({name})", f"](../guides/{name})")
    out = out.replace("](datalog-reference.md)", "](datalog.md)")
    out = out.replace("](contributing.md)", "](../contributing.md)")
    out = out.replace("](LICENSE)", f"]({GITHUB_BLOB_MAIN}/LICENSE)")
    return out


def _rewrite_contributing(text: str) -> str:
    out = text
    out = out.replace("](test/)", f"]({GITHUB_TREE_MAIN}/test)")
    out = out.replace("](LICENSE)", f"]({GITHUB_BLOB_MAIN}/LICENSE)")
    return out


def _build_api_mbti_en() -> str:
    root_mbti = _read("datalog/pkg.generated.mbti").strip()
    lat_mbti = _read("datalog/lattice/pkg.generated.mbti").strip()
    return "\n".join(
        [
            "# Public API Reference (`.mbti`)",
            "",
            "Frozen public MoonBit 1.0 interface signatures generated by `moon -C datalog info`.",
            "",
            "- **Interactive API docs**: run `moon -C datalog doc --serve` locally or browse published docs on [mooncakes.io](https://mooncakes.io/docs/wehhew/latticelog)",
            "- **Package guide**: [Package Guide (`wehhew/latticelog`)](datalog.md)",
            "- **Standalone lattices**: [Standalone Lattices (`wehhew/latticelog/lattice`)](lattice.md)",
            "",
            "---",
            "",
            "## `wehhew/latticelog`",
            "",
            "```moonbit",
            root_mbti,
            "```",
            "",
            "---",
            "",
            "## `wehhew/latticelog/lattice`",
            "",
            "```moonbit",
            lat_mbti,
            "```",
            "",
        ]
    )


def _build_api_mbti_zh() -> str:
    root_mbti = _read("datalog/pkg.generated.mbti").strip()
    lat_mbti = _read("datalog/lattice/pkg.generated.mbti").strip()
    return "\n".join(
        [
            "# 公开 API 接口速查（`.mbti`）",
            "",
            "下面是由 `moon -C datalog info` 自动生成的冻结公开接口签名，所有外部项目只需要看这里就能知道全部可调用的方法与类型。",
            "",
            "- **交互式 API 文档**：本地运行 `moon -C datalog doc --serve` 预览，或直接查阅已发布的 [mooncakes.io](https://mooncakes.io/docs/wehhew/latticelog) 文档页",
            "- **中文包总览**：[包使用总览（`wehhew/latticelog`）](datalog.md)",
            "- **独立格包指南**：[独立格包指南（`wehhew/latticelog/lattice`）](lattice.md)",
            "",
            "---",
            "",
            "## `wehhew/latticelog`（规则引擎主包）",
            "",
            "```moonbit",
            root_mbti,
            "```",
            "",
            "---",
            "",
            "## `wehhew/latticelog/lattice`（独立格组件子包）",
            "",
            "```moonbit",
            lat_mbti,
            "```",
            "",
        ]
    )


def prepare_docs_site(out_dir: Path = DEFAULT_OUT) -> list[str]:
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    written: list[str] = []

    def emit(rel_dest: str, content: str, *, lang: str | None = None, peer: str | None = None) -> None:
        final = content
        if lang and peer:
            final = _inject_lang_bar(final, current_lang=lang, peer_rel_link=_rel_link(rel_dest, peer))
        _write(out_dir / rel_dest, final)
        written.append(rel_dest)

    # Bilingual home pages (already carry top English | 简体中文 switcher)
    emit("index.md", _rewrite_root_en(_read("README.md")))
    emit("zh/index.md", _rewrite_root_zh(_read("README.zh-CN.md")))

    # 8 topic guides in both English and 简体中文
    for name in GUIDE_FILES:
        en_dest = f"guides/{name}"
        zh_dest = f"zh/guides/{name}"
        emit(en_dest, _rewrite_guide_en(_read(f"docs/{name}")), lang="en", peer=zh_dest)
        emit(zh_dest, _rewrite_guide_zh(_read(f"docs/zh/{name}")), lang="zh", peer=en_dest)

    # Package references, frozen .mbti API reference, and contributing guide in both languages
    emit(
        "reference/datalog.md",
        _rewrite_datalog_en(_read("datalog/README.md")),
        lang="en",
        peer="zh/reference/datalog.md",
    )
    emit(
        "zh/reference/datalog.md",
        _rewrite_datalog_zh(_read("docs/zh/datalog-reference.md")),
        lang="zh",
        peer="reference/datalog.md",
    )

    emit(
        "reference/lattice.md",
        _rewrite_lattice_en(_read("datalog/lattice/README.md")),
        lang="en",
        peer="zh/reference/lattice.md",
    )
    emit(
        "zh/reference/lattice.md",
        _rewrite_lattice_zh(_read("docs/zh/lattice-reference.md")),
        lang="zh",
        peer="reference/lattice.md",
    )

    emit(
        "reference/api-mbti.md",
        _build_api_mbti_en(),
        lang="en",
        peer="zh/reference/api-mbti.md",
    )
    emit(
        "zh/reference/api-mbti.md",
        _build_api_mbti_zh(),
        lang="zh",
        peer="reference/api-mbti.md",
    )

    emit(
        "contributing.md",
        _rewrite_contributing(_read("CONTRIBUTING.md")),
        lang="en",
        peer="zh/contributing.md",
    )
    emit(
        "zh/contributing.md",
        _rewrite_contributing(_read("docs/zh/contributing.md")),
        lang="zh",
        peer="contributing.md",
    )

    og_src = REPO_ROOT / "playground" / "web" / "og-card.png"
    if og_src.is_file():
        og_dst = out_dir / "assets" / "og-card.png"
        og_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(og_src, og_dst)

    return written


def main() -> int:
    parser = argparse.ArgumentParser(description="Prepare bilingual MkDocs site sources for latticelog.")
    parser.add_argument(
        "--out",
        type=Path,
        default=DEFAULT_OUT,
        help="Destination directory for assembled Markdown sources (default: _build/docs_src).",
    )
    args = parser.parse_args()
    written = prepare_docs_site(args.out)
    print(f"Prepared {len(written)} bilingual documentation pages in {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
