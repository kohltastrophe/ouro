#!/usr/bin/env python3
"""Audit Ouro's public API doc comments and https://ouro.kohl.gg documentation links."""

from __future__ import annotations

import argparse
import fnmatch
import pathlib
import re
import sys
import tomllib

BASE_URL = "https://ouro.kohl.gg"
DOC_URL_RE = re.compile(r"https://ouro\.kohl\.gg(/[^\s\)\"\>]*)")
MARKDOWN_DOC_LINK_RE = re.compile(r"\]\((?:https://ouro\.kohl\.gg)?(/(?:api|guide)(?:/[^\s\)\"\>]*)?)\)")
MARKDOWN_API_LINK_RE = MARKDOWN_DOC_LINK_RE
OPEN_DOC_LINK_RE = re.compile(r"\[Open Documentation\]\(https://ouro\.kohl\.gg/[^\s\)]+\)")
TRIPLE_DASH_DIRECTIVE = re.compile(r"^---\s*@(ignore|private|within|class|param|return|deprecated|tag)\b")
TRIPLE_DASH_LINE = re.compile(r"^---(?:\s|$)")
EXPORT_TYPE_DECL = re.compile(r"^export\s+type\s+(?:function\s+)?([A-Za-z_]\w*)")
LOCAL_TYPE_DECL = re.compile(r"^type\s+([A-Za-z_]\w*)\b")
TABLE_FN_DECL = re.compile(r"^function\s+([A-Za-z_]\w*)[.:]([A-Za-z_]\w*)")
TABLE_PROP_DECL = re.compile(r"^(Token\.names)\s*=")
IGNORED_TABLE_DECL = re.compile(r"^(?:local|const)\s+([A-Za-z_]\w*)\b")
RETURN_FREEZE_OPEN = re.compile(r"^return\s+table\.freeze\(\{")
PACKAGE_FIELD_DECL = re.compile(r"^package\.([A-Za-z_]\w*)\s*=")
LOCAL_MOD_TABLE_OPEN = re.compile(r"^local\s+(Bytecode|Profiles)\s*=\s*\{")
TABLE_KEY_ENTRY = re.compile(r"^\t([A-Za-z_]\w*)\s*=")
TYPE_METHOD_FIELD = re.compile(r"^\t([A-Za-z_]\w*)\s*:\s*\(")
TYPE_PROP_FIELD = re.compile(r"^\t(?:(?:read|write)\s+)?([A-Za-z_]\w*)\s*:")
TYPE_FIELD_TYPES_WITH_URL_METHODS = frozenset(
    {"Arena", "ParseResult", "ParserContext", "BytecodeBuilder", "CompileResult", "Sandbox"}
)
PUBLIC_API_TYPE_OPEN = re.compile(r"^type\s+PublicApi\s*=\s*\{")
LOCAL_MODULE_TABLE_START = re.compile(r"^local\s+[A-Za-z_]\w*\s*=\s*\{")


def load_doc_config(repo_root: pathlib.Path) -> tuple[list[str], set[str]]:
    cfg_path = repo_root / "luaudocs.toml"
    data = tomllib.loads(cfg_path.read_text(encoding="utf-8"))
    source = data.get("source", {})
    entries = list(source.get("entries", ["src"]))
    excludes = set(source.get("exclude", []))
    return entries, excludes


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


def discover_public_files(repo_root: pathlib.Path) -> list[pathlib.Path]:
    entries, excludes = load_doc_config(repo_root)
    files: list[pathlib.Path] = []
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


def _vitepress_slug(heading: str) -> str:
    custom = re.search(r"\{#([A-Za-z0-9_-]+)\}\s*$", heading)
    if custom:
        return custom.group(1)
    text = re.sub(r"\s*\{#.*\}\s*$", "", heading)
    text = re.sub(r"`", "", text)
    text = re.sub(r"<[^>]+>", "", text)
    text = text.lower()
    text = re.sub(r"[^a-z0-9]+", "-", text).strip("-")
    if text and text[0].isdigit():
        text = "_" + text
    return text


def _extract_markdown_anchors(text: str) -> set[str]:
    anchors: set[str] = set()
    seen_counts: dict[str, int] = {}
    in_fence = False
    for line in text.splitlines():
        stripped = line.lstrip()
        if stripped.startswith(("```", "~~~")):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        m = re.match(r"^#{1,6}\s+(.+)$", line)
        if not m:
            continue
        slug = _vitepress_slug(m.group(1).strip())
        if not slug:
            continue
        if slug in seen_counts:
            seen_counts[slug] += 1
            anchors.add(f"{slug}-{seen_counts[slug]}")
        else:
            seen_counts[slug] = 0
            anchors.add(slug)
    return anchors


def discover_markdown_files(repo_root: pathlib.Path) -> list[pathlib.Path]:
    files: list[pathlib.Path] = []
    readme = repo_root / "README.md"
    if readme.is_file():
        files.append(readme)
    docs_root = repo_root / ".luaudocs"
    if docs_root.is_dir():
        root_index = docs_root / "index.md"
        if root_index.is_file():
            files.append(root_index)
        guide_root = docs_root / "guide"
        if guide_root.is_dir():
            files.extend(sorted(guide_root.rglob("*.md")))
    return files


def build_link_index(repo_root: pathlib.Path, excludes: set[str], require_dist: bool = False) -> tuple[bool, dict[str, set[str]]]:
    dist = repo_root / ".luaudocs" / ".vitepress" / "dist"
    if dist.is_dir():
        routes: dict[str, set[str]] = {}
        for html_path in dist.rglob("*.html"):
            rel = "/" + html_path.relative_to(dist).as_posix()
            if rel.endswith("/index.html"):
                rel = rel[: -len("/index.html")] or "/"
            elif rel.endswith(".html"):
                rel = rel[: -len(".html")]
            routes[rel] = set(re.findall(r'\bid="([^"]+)"', html_path.read_text(encoding="utf-8")))
        return True, routes
    if require_dist:
        raise FileNotFoundError(f"Built docs directory not found at {dist}; run `luaudocs build --strict` first")

    routes = {"/": set()}
    guide_root = repo_root / ".luaudocs" / "guide"
    if guide_root.is_dir():
        for md_path in guide_root.rglob("*.md"):
            rel = "/guide/" + md_path.relative_to(guide_root).as_posix()[: -len(".md")]
            if rel.endswith("/index"):
                rel = rel[: -len("/index")]
            routes[rel] = _extract_markdown_anchors(md_path.read_text(encoding="utf-8"))

    entries, _ = load_doc_config(repo_root)
    for entry in entries:
        base = repo_root / entry
        if not base.is_dir():
            continue
        for luau_path in base.rglob("*.luau"):
            repo_rel = luau_path.relative_to(repo_root).as_posix()
            if _is_excluded(repo_rel, excludes):
                continue
            rel_sub = luau_path.relative_to(base)
            if rel_sub.as_posix() == "init.luau":
                mod = "Ouro"
            elif rel_sub.name == "init.luau":
                mod = rel_sub.parent.name
            else:
                mod = rel_sub.stem
            routes[f"/api/{mod}"] = set()

    api_root = repo_root / ".luaudocs" / "api"
    if api_root.is_dir():
        for md_path in sorted(api_root.glob("*.md")):
            anchors = _extract_markdown_anchors(md_path.read_text(encoding="utf-8"))
            if md_path.stem == "index":
                routes["/api"] = anchors
            else:
                routes[f"/api/{md_path.stem}"] = anchors
    return False, routes


def _preceding_doc_block(lines: list[str], decl_idx: int) -> tuple[bool, bool, str]:
    """Inspect comments immediately preceding line `decl_idx`.

    Returns `(has_skip_tag, has_block_doc, block_text)`.
    """
    k = decl_idx - 1
    while k >= 0 and lines[k].strip() == "@native":
        k -= 1
    has_skip_tag = False
    while k >= 0:
        s = lines[k].strip()
        if s.startswith("---"):
            if re.match(r"^---\s*@(ignore|private)\b", s):
                has_skip_tag = True
            k -= 1
        elif s.endswith("]]"):
            blk = [lines[k]]
            if not s.startswith("--[["):
                k -= 1
                while k >= 0:
                    blk.append(lines[k])
                    if lines[k].strip().startswith("--[["):
                        break
                    k -= 1
            return has_skip_tag, True, "\n".join(reversed(blk))
        elif s.startswith("--"):
            k -= 1
        else:
            break
    return has_skip_tag, False, ""


def audit_file(
    path: pathlib.Path,
    repo_root: pathlib.Path,
    has_dist: bool,
    link_routes: dict[str, set[str]],
    require_dist: bool = False,
) -> list[str]:
    text = path.read_text(encoding="utf-8")
    lines = text.splitlines()
    try:
        repo_rel = path.resolve().relative_to(repo_root.resolve()).as_posix()
    except ValueError:
        repo_rel = path.as_posix()

    hits: list[str] = []

    idx = 0
    while idx < len(lines) and (lines[idx].strip() == "" or lines[idx].lstrip().startswith("--!")):
        idx += 1
    if idx >= len(lines) or not lines[idx].lstrip().startswith("--[["):
        hits.append(f"{repo_rel}:{idx + 1 if idx < len(lines) else 1}: missing leading `--[[ ... ]]` module doc block")
    else:
        end = idx
        while end < len(lines) and "]]" not in lines[end]:
            end += 1
        header = "\n".join(lines[idx : end + 1])
        if not OPEN_DOC_LINK_RE.search(header):
            hits.append(f"{repo_rel}:{idx + 1}: module doc block missing `[Open Documentation]({BASE_URL}/...)` link")
        if end + 1 < len(lines):
            after_header = lines[end + 1].strip()
            if (
                after_header != ""
                and not after_header.startswith("--")
                and not LOCAL_MODULE_TABLE_START.match(after_header)
            ):
                hits.append(
                    f"{repo_rel}:{end + 1}: add a blank line after module doc block `]]` so luaudocs attaches it to the module"
                )

    ignored_tables: set[str] = set()
    in_block = False
    in_export_table = False
    active_type_name: str | None = None
    brace_depth = 0
    in_public_api = False
    public_api_depth = 0
    public_api_props: list[tuple[str, int, bool]] = []
    package_fields: set[str] = set()

    for i, line in enumerate(lines):
        stripped = line.strip()
        if in_block:
            if "]]" in line:
                in_block = False
        elif stripped.startswith("--[["):
            if "]]" not in stripped[4:]:
                in_block = True
        else:
            if TRIPLE_DASH_LINE.match(line) and not TRIPLE_DASH_DIRECTIVE.match(line) and stripped != "---":
                hits.append(f"{repo_rel}:{i + 1}: use `--[[ ... ]]` for public doc comments instead of `---`")

            if i > 0 and TRIPLE_DASH_DIRECTIVE.match(lines[i - 1]) and re.match(r"^---\s*@(ignore|private)\b", lines[i - 1]):
                m_tbl = IGNORED_TABLE_DECL.match(line)
                if m_tbl:
                    ignored_tables.add(m_tbl.group(1))

            m_local_type = LOCAL_TYPE_DECL.match(line)
            if m_local_type:
                has_skip, _, _ = _preceding_doc_block(lines, i)
                if not has_skip:
                    hits.append(
                        f"{repo_rel}:{i + 1}: non-exported `type {m_local_type.group(1)}` must be tagged `--- @ignore`"
                    )

            m_exp = EXPORT_TYPE_DECL.match(line)
            m_fn = TABLE_FN_DECL.match(line)
            m_prop = TABLE_PROP_DECL.match(line)
            m_pkg = PACKAGE_FIELD_DECL.match(line) if repo_rel == "src/init.luau" else None
            if m_pkg:
                package_fields.add(m_pkg.group(1))
            if repo_rel == "src/init.luau":
                if PUBLIC_API_TYPE_OPEN.match(line):
                    in_public_api = True
                    public_api_depth = line.count("{") - line.count("}")
                elif in_public_api:
                    if public_api_depth == 1:
                        m_api_field = TYPE_PROP_FIELD.match(line)
                        if m_api_field and not TYPE_METHOD_FIELD.match(line):
                            is_module_req = "typeof(require(" in line and ")." not in line
                            public_api_props.append((m_api_field.group(1), i + 1, is_module_req))
                    public_api_depth += line.count("{") - line.count("}")
                    if public_api_depth <= 0:
                        in_public_api = False

            if m_exp or (m_fn and m_fn.group(1) not in ignored_tables) or m_prop or m_pkg:
                has_skip, has_blk, blk_text = _preceding_doc_block(lines, i)
                if not has_skip and not (has_blk and OPEN_DOC_LINK_RE.search(blk_text)):
                    if m_exp:
                        target_name = m_exp.group(1)
                    elif m_fn:
                        target_name = f"{m_fn.group(1)}.{m_fn.group(2)}"
                    elif m_prop:
                        target_name = m_prop.group(1)
                    else:
                        target_name = f"package.{m_pkg.group(1)}"  # type: ignore[union-attr]
                    hits.append(
                        f"{repo_rel}:{i + 1}: `{target_name}` missing `--[[ ... ]]` doc block with `[Open Documentation]`"
                    )

            if m_exp and line.rstrip().endswith("{"):
                active_type_name = m_exp.group(1)
                brace_depth = line.count("{") - line.count("}")
            elif active_type_name is not None:
                if brace_depth == 1:
                    m_field = TYPE_PROP_FIELD.match(line)
                    if m_field:
                        fname = m_field.group(1)
                        has_skip, has_blk, blk_text = _preceding_doc_block(lines, i)
                        if not has_skip:
                            if not has_blk:
                                hits.append(
                                    f"{repo_rel}:{i + 1}: `{active_type_name}.{fname}` missing `--[[ ... ]]` doc block"
                                )
                            elif (
                                active_type_name in TYPE_FIELD_TYPES_WITH_URL_METHODS
                                and TYPE_METHOD_FIELD.match(line)
                                and not OPEN_DOC_LINK_RE.search(blk_text)
                            ):
                                hits.append(
                                    f"{repo_rel}:{i + 1}: method `{active_type_name}.{fname}` missing `[Open Documentation]` link"
                                )
                brace_depth += line.count("{") - line.count("}")
                if brace_depth <= 0:
                    active_type_name = None

            if RETURN_FREEZE_OPEN.match(line) or LOCAL_MOD_TABLE_OPEN.match(line):
                in_export_table = True
            elif in_export_table:
                if line.startswith("}") or line.startswith("})"):
                    in_export_table = False
                else:
                    m_key = TABLE_KEY_ENTRY.match(line)
                    if m_key:
                        has_skip, has_blk, blk_text = _preceding_doc_block(lines, i)
                        if not has_skip and not (has_blk and OPEN_DOC_LINK_RE.search(blk_text)):
                            hits.append(
                                f"{repo_rel}:{i + 1}: exported member `{m_key.group(1)}` missing `--[[ ... ]]` doc block with `[Open Documentation]`"
                            )

        for match in DOC_URL_RE.finditer(line):
            path_part = match.group(1)
            route, _, frag = path_part.partition("#")
            if route == "":
                route = "/"
            if route not in link_routes:
                hits.append(f"{repo_rel}:{i + 1}: broken doc link route `{path_part}`")
            elif frag:
                anchors = link_routes[route]
                if (has_dist or route.startswith("/guide") or (route.startswith("/api") and anchors)) and frag not in anchors:
                    hits.append(f"{repo_rel}:{i + 1}: broken doc link anchor `{path_part}`")

    if repo_rel == "src/init.luau" and public_api_props:
        for prop_name, line_no, is_module_req in public_api_props:
            if not is_module_req and prop_name not in package_fields:
                hits.append(
                    f"{repo_rel}:{line_no}: PublicApi property `{prop_name}` must be assigned on `package.{prop_name}` or typed `typeof(require(...))` so luaudocs documents it"
                )
        ouro_md = repo_root / ".luaudocs" / "api" / "Ouro.md"
        if ouro_md.is_file() and (require_dist or ouro_md.stat().st_mtime >= path.stat().st_mtime):
            ouro_text = ouro_md.read_text(encoding="utf-8")
            documented_props = set(re.findall(r"^### `([A-Za-z_]\w*)`", ouro_text, re.MULTILINE))
            for prop_name, line_no, _ in public_api_props:
                if prop_name not in documented_props:
                    hits.append(
                        f"{repo_rel}:{line_no}: PublicApi property `{prop_name}` missing from `.luaudocs/api/Ouro.md`"
                    )

    return hits


def audit_markdown_file(
    path: pathlib.Path,
    repo_root: pathlib.Path,
    has_dist: bool,
    link_routes: dict[str, set[str]],
) -> list[str]:
    text = path.read_text(encoding="utf-8")
    try:
        repo_rel = path.resolve().relative_to(repo_root.resolve()).as_posix()
    except ValueError:
        repo_rel = path.as_posix()

    hits: list[str] = []
    in_fence = False
    has_api_pages = has_dist or (repo_root / ".luaudocs" / "api").is_dir()
    for i, line in enumerate(text.splitlines()):
        stripped = line.lstrip()
        if stripped.startswith(("```", "~~~")):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        for match in MARKDOWN_DOC_LINK_RE.finditer(line):
            path_part = match.group(1)
            route, _, frag = path_part.partition("#")
            if route != "/" and route.endswith("/"):
                route = route[:-1]
            if route not in link_routes:
                if route.startswith("/guide") or has_api_pages:
                    hits.append(f"{repo_rel}:{i + 1}: broken doc link route `{path_part}`")
            elif frag:
                anchors = link_routes[route]
                if (has_dist or route.startswith("/guide") or anchors) and frag not in anchors:
                    hits.append(f"{repo_rel}:{i + 1}: broken doc link anchor `{path_part}`")
    return hits


def _extract_export_type_docblocks(path: pathlib.Path) -> dict[str, tuple[int, str]]:
    lines = path.read_text(encoding="utf-8").splitlines()
    docs: dict[str, tuple[int, str]] = {}
    in_block = False
    for i, line in enumerate(lines):
        stripped = line.strip()
        if in_block:
            if "]]" in line:
                in_block = False
            continue
        if stripped.startswith("--[["):
            if "]]" not in stripped[4:]:
                in_block = True
            continue
        m = EXPORT_TYPE_DECL.match(line)
        if not m:
            continue
        has_skip, has_blk, blk_text = _preceding_doc_block(lines, i)
        if has_skip:
            continue
        docs[m.group(1)] = (i + 1, blk_text if has_blk else "")
    return docs


def audit_type_docblock_parity(repo_root: pathlib.Path) -> list[str]:
    canonical_rel = "src/Types.luau"
    mirror_rels = ("src/init.luau", "init.luau")
    canonical_path = repo_root / canonical_rel
    if not canonical_path.is_file():
        return []
    existing_mirrors = [rel for rel in mirror_rels if (repo_root / rel).is_file()]
    if not existing_mirrors:
        return []

    canonical_docs = _extract_export_type_docblocks(canonical_path)
    hits: list[str] = []
    for rel in existing_mirrors:
        mirror_docs = _extract_export_type_docblocks(repo_root / rel)
        for name in sorted(set(canonical_docs) - set(mirror_docs)):
            line_no, _ = canonical_docs[name]
            hits.append(f"{rel}:1: missing exported type `{name}` declared in `{canonical_rel}:{line_no}`")
        for name in sorted(set(mirror_docs) - set(canonical_docs)):
            line_no, _ = mirror_docs[name]
            hits.append(f"{rel}:{line_no}: extra exported type `{name}` not declared in `{canonical_rel}`")
        for name in sorted(set(canonical_docs) & set(mirror_docs)):
            c_line, c_doc = canonical_docs[name]
            m_line, m_doc = mirror_docs[name]
            if m_doc != c_doc:
                hits.append(
                    f"{rel}:{m_line}: docblock for `export type {name}` drifted from `{canonical_rel}:{c_line}`"
                )
    return hits


def run_audit(repo_root: pathlib.Path, require_dist: bool = False) -> list[str]:
    _, excludes = load_doc_config(repo_root)
    has_dist, link_routes = build_link_index(repo_root, excludes, require_dist=require_dist)
    hits: list[str] = []
    for path in discover_public_files(repo_root):
        hits.extend(audit_file(path, repo_root, has_dist, link_routes, require_dist=require_dist))
    hits.extend(audit_type_docblock_parity(repo_root))
    for md_path in discover_markdown_files(repo_root):
        hits.extend(audit_markdown_file(md_path, repo_root, has_dist, link_routes))
    return hits


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent.parent,
        help="Path to the Ouro repository root",
    )
    parser.add_argument(
        "--require-dist",
        action="store_true",
        help="Fail if .luaudocs/.vitepress/dist is not built (checks exact HTML anchor IDs)",
    )
    args = parser.parse_args(argv)
    repo_root = args.repo.resolve()

    hits = run_audit(repo_root, require_dist=args.require_dist)
    for hit in hits:
        print(hit, file=sys.stderr)
    print(f"audit_docs: {len(hits)} findings across {len(discover_public_files(repo_root))} public files")
    return 1 if hits else 0


if __name__ == "__main__":
    raise SystemExit(main())
