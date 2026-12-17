#!/usr/bin/env python3
"""Extract, type-check, and execute every fenced Luau code block in Ouro documentation and public API doc comments."""

from __future__ import annotations

import argparse
import fnmatch
import json
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import tomllib
from dataclasses import dataclass
from pathlib import Path

FENCE_OPEN_RE = re.compile(r"^```luau(?:\s+(.*))?$")
FENCE_CLOSE_RE = re.compile(r"^```\s*$")
REQUIRE_OURO_RE = re.compile(r'require\(\s*["\']\./ouro["\']\s*\)')


@dataclass(frozen=True)
class Snippet:
    source_file: Path
    start_line: int
    code: str
    parse_only: bool


def discover_markdown_files(repo_root: Path) -> list[Path]:
    files: list[Path] = []
    readme = repo_root / "README.md"
    if readme.is_file():
        files.append(readme)
    docs_index = repo_root / ".luaudocs" / "index.md"
    if docs_index.is_file():
        files.append(docs_index)
    guide_dir = repo_root / ".luaudocs" / "guide"
    if guide_dir.is_dir():
        for md in sorted(guide_dir.rglob("*.md")):
            files.append(md)
    return files


def _is_excluded(rel: str, excludes: set[str]) -> bool:
    if rel in excludes:
        return True
    for pat in excludes:
        if pat.endswith("/**"):
            prefix = pat[:-2]
            if rel.startswith(prefix):
                return True
        elif fnmatch.fnmatch(rel, pat):
            return True
    return False


def discover_luau_doc_files(repo_root: Path) -> list[Path]:
    cfg_path = repo_root / "luaudocs.toml"
    entries = ["src"]
    excludes: set[str] = set()
    if cfg_path.is_file():
        data = tomllib.loads(cfg_path.read_text(encoding="utf-8"))
        source = data.get("source", {})
        entries = list(source.get("entries", ["src"]))
        excludes = set(source.get("exclude", []))

    files: list[Path] = []
    root_init = repo_root / "init.luau"
    if root_init.is_file() and not _is_excluded("init.luau", excludes):
        files.append(root_init)
    for entry in entries:
        base = repo_root / entry
        if not base.is_dir():
            continue
        for luau_path in sorted(base.rglob("*.luau")):
            rel = luau_path.relative_to(repo_root).as_posix()
            if not _is_excluded(rel, excludes):
                files.append(luau_path)
    return files


def extract_snippets(md_path: Path) -> list[Snippet]:
    snippets: list[Snippet] = []
    lines = md_path.read_text(encoding="utf-8").splitlines()
    in_fence = False
    fence_start = 0
    parse_only = False
    buf: list[str] = []

    for idx, line in enumerate(lines, start=1):
        if not in_fence:
            m = FENCE_OPEN_RE.match(line.strip())
            if m:
                in_fence = True
                fence_start = idx + 1
                meta = (m.group(1) or "").strip()
                prev = lines[idx - 2].strip() if idx >= 2 else ""
                parse_only = ("parse-only" in meta) or ("doc:parse-only" in prev)
                buf = []
        else:
            if FENCE_CLOSE_RE.match(line.strip()):
                snippets.append(
                    Snippet(
                        source_file=md_path,
                        start_line=fence_start,
                        code="\n".join(buf) + "\n",
                        parse_only=parse_only,
                    )
                )
                in_fence = False
                buf = []
            else:
                buf.append(line)

    if in_fence:
        raise ValueError(f"{md_path}:{fence_start}: unclosed ```luau code fence")
    return snippets


def extract_luau_doc_snippets(luau_path: Path) -> list[Snippet]:
    snippets: list[Snippet] = []
    lines = luau_path.read_text(encoding="utf-8").splitlines()
    in_block = False
    in_fence = False
    fence_start = 0
    parse_only = False
    buf: list[str] = []

    for idx, line in enumerate(lines, start=1):
        stripped = line.strip()
        if not in_block:
            if stripped.startswith("--[["):
                if "]]" not in stripped[4:]:
                    in_block = True
            continue

        if "]]" in line:
            if in_fence:
                raise ValueError(f"{luau_path}:{fence_start}: unclosed ```luau code fence in doc comment")
            in_block = False
            continue

        if not in_fence:
            m = FENCE_OPEN_RE.match(stripped)
            if m:
                in_fence = True
                fence_start = idx + 1
                meta = (m.group(1) or "").strip()
                prev = lines[idx - 2].strip() if idx >= 2 else ""
                parse_only = ("parse-only" in meta) or ("doc:parse-only" in prev)
                buf = []
        else:
            if FENCE_CLOSE_RE.match(stripped):
                dedented = textwrap.dedent("\n".join(buf)).strip("\n") + "\n"
                snippets.append(
                    Snippet(
                        source_file=luau_path,
                        start_line=fence_start,
                        code=dedented,
                        parse_only=parse_only,
                    )
                )
                in_fence = False
                buf = []
            else:
                buf.append(line)

    if in_fence:
        raise ValueError(f"{luau_path}:{fence_start}: unclosed ```luau code fence in doc comment")
    return deduplicate_snippets(snippets)


def deduplicate_snippets(snippets: list[Snippet]) -> list[Snippet]:
    """Deduplicate identical snippets within the same source file, keeping executable copies over parse-only ones."""
    deduped: list[Snippet] = []
    seen: dict[tuple[Path, str], int] = {}
    for snip in snippets:
        key = (snip.source_file, snip.code)
        existing_idx = seen.get(key)
        if existing_idx is None:
            seen[key] = len(deduped)
            deduped.append(snip)
        elif deduped[existing_idx].parse_only and not snip.parse_only:
            deduped[existing_idx] = snip
    return deduped


def rewrite_snippet_code(code: str) -> str:
    rewritten = REQUIRE_OURO_RE.sub('require("@ouro")', code)
    if not rewritten.lstrip().startswith("--!"):
        rewritten = "--!strict\n" + rewritten
    return rewritten


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to the Ouro repository root",
    )
    parser.add_argument(
        "--no-typecheck",
        action="store_true",
        help="Skip luau-lsp static type checking of extracted snippets",
    )
    args = parser.parse_args(argv)
    repo_root = args.repo.resolve()

    luau_bin = shutil.which("luau")
    if not luau_bin:
        print("error: `luau` binary not found in PATH", file=sys.stderr)
        return 1

    lsp_bin = None if args.no_typecheck else shutil.which("luau-lsp")
    if not args.no_typecheck and not lsp_bin:
        print("error: `luau-lsp` binary not found in PATH (pass --no-typecheck to skip)", file=sys.stderr)
        return 1

    md_files = discover_markdown_files(repo_root)
    luau_files = discover_luau_doc_files(repo_root)
    snippets: list[Snippet] = []
    for md in md_files:
        snippets.extend(extract_snippets(md))
    for lf in luau_files:
        snippets.extend(extract_luau_doc_snippets(lf))

    if len(snippets) < 10:
        print(f"error: expected at least 10 Luau doc snippets, found {len(snippets)}", file=sys.stderr)
        return 1

    failures: list[str] = []
    with tempfile.TemporaryDirectory(prefix="ouro-doc-snippets-") as tmp:
        tmp_dir = Path(tmp)
        (tmp_dir / ".luaurc").write_text(
            json.dumps({"languageMode": "strict", "aliases": {"ouro": str(repo_root)}}, indent=2),
            encoding="utf-8",
        )

        snippet_files: list[tuple[Snippet, Path]] = []
        for idx, snip in enumerate(snippets, start=1):
            rel = snip.source_file.relative_to(repo_root)
            safe_name = re.sub(r"[^a-zA-Z0-9]+", "_", str(rel)).strip("_")
            out_path = tmp_dir / f"{idx:02d}_{safe_name}_L{snip.start_line}.luau"
            out_path.write_text(rewrite_snippet_code(snip.code), encoding="utf-8")
            snippet_files.append((snip, out_path))

        # 1. Static strict typecheck under both old and new solvers via luau-lsp
        if lsp_bin:
            for solver_name, use_new_solver in (("old", False), ("new", True)):
                settings_path = tmp_dir / f"settings-{solver_name}.json"
                settings_path.write_text(
                    json.dumps(
                        {
                            "luau-lsp.fflags.override": {
                                "LuauSolverV2": "true" if use_new_solver else "false",
                            }
                        }
                    ),
                    encoding="utf-8",
                )
                cmd = [
                    lsp_bin,
                    "analyze",
                    f"--settings={settings_path}",
                    "--platform=standard",
                    *[str(p) for _, p in snippet_files],
                ]
                proc = subprocess.run(cmd, cwd=repo_root, capture_output=True, text=True, timeout=120)
                if proc.returncode != 0:
                    output = (proc.stdout + "\n" + proc.stderr).strip()
                    failures.append(f"luau-lsp ({solver_name} solver) failed:\n{output}")

        # 2. Runtime execution under `luau`
        executed = 0
        for snip, path in snippet_files:
            if snip.parse_only:
                continue
            executed += 1
            proc = subprocess.run([luau_bin, str(path)], cwd=repo_root, capture_output=True, text=True, timeout=60)
            if proc.returncode != 0:
                rel = snip.source_file.relative_to(repo_root)
                output = (proc.stdout + "\n" + proc.stderr).strip()
                failures.append(f"runtime error in {rel}:{snip.start_line}:\n{output}")

    if failures:
        for msg in failures:
            print(msg, file=sys.stderr)
        print(
            f"doc-snippets: FAILED ({len(failures)} error(s) across {len(snippets)} snippets in {len(md_files) + len(luau_files)} files)",
            file=sys.stderr,
        )
        return 1

    print(
        f"doc-snippets: ok ({len(snippets)} snippets extracted, {executed} executed, "
        f"{'old+new solver typechecked' if lsp_bin else 'typecheck skipped'} across "
        f"{len(md_files)} markdown + {len(luau_files)} luau files)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
