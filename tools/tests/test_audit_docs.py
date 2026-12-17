from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "tools" / "audit_docs.py"


def load_module():
    spec = importlib.util.spec_from_file_location("audit_docs", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    import sys

    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


class AuditDocsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mod = load_module()

    def test_repo_passes_audit(self) -> None:
        hits = self.mod.run_audit(REPO_ROOT, require_dist=False)
        self.assertEqual(hits, [])

    def test_detects_missing_module_header_stray_triple_dash_and_broken_links(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "luaudocs.toml").write_text('[source]\nentries = ["src"]\nexclude = []\n', encoding="utf-8")
            (root / ".luaudocs" / "guide" / "pipeline").mkdir(parents=True)
            (root / ".luaudocs" / "guide" / "pipeline" / "parsing.md").write_text(
                "# Parsing & AST\n\n## Valid Section\n",
                encoding="utf-8",
            )
            (root / "src").mkdir()
            (root / "src" / "Sample.luau").write_text(
                "\n".join(
                    [
                        "--!strict",
                        "--- stray triple dash prose",
                        "type LocalAlias = number",
                        "export type Foo = number",
                        "local Sample = {}",
                        "function Sample.bar(): () end",
                        "return Sample",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )

            hits = self.mod.run_audit(root, require_dist=False)
            joined = "\n".join(hits)
            self.assertIn("missing leading `--[[ ... ]]` module doc block", joined)
            self.assertIn("use `--[[ ... ]]` for public doc comments instead of `---`", joined)
            self.assertIn("non-exported `type LocalAlias` must be tagged `--- @ignore`", joined)
            self.assertIn("`Foo` missing `--[[ ... ]]` doc block", joined)
            self.assertIn("`Sample.bar` missing `--[[ ... ]]` doc block", joined)

    def test_validates_dist_html_anchors_and_ignore_tags(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "luaudocs.toml").write_text('[source]\nentries = ["src"]\nexclude = []\n', encoding="utf-8")
            dist_guide = root / ".luaudocs" / ".vitepress" / "dist" / "guide"
            dist_guide.mkdir(parents=True)
            (dist_guide / "intro.html").write_text('<h1 id="intro">Intro</h1><h2 id="ok-anchor">OK</h2>', encoding="utf-8")
            (root / "src").mkdir()
            (root / "src" / "Good.luau").write_text(
                "\n".join(
                    [
                        "--!strict",
                        "--[[",
                        "Sample module.",
                        "",
                        "[Open Documentation](https://ouro.kohl.gg/guide/intro#ok-anchor)",
                        "]]",
                        "--- @ignore",
                        "type Hidden = number",
                        "--[[",
                        "Public type.",
                        "",
                        "[Open Documentation](https://ouro.kohl.gg/guide/intro#missing-anchor)",
                        "]]",
                        "export type Public = Hidden",
                        "return {}",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )

            hits = self.mod.run_audit(root, require_dist=True)
            self.assertEqual(len(hits), 1)
            self.assertIn("broken doc link anchor `/guide/intro#missing-anchor`", hits[0])

    def test_detects_missing_blank_line_after_module_doc_and_compile_result_method_links(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "luaudocs.toml").write_text('[source]\nentries = ["src"]\nexclude = []\n', encoding="utf-8")
            (root / ".luaudocs" / "guide" / "pipeline").mkdir(parents=True)
            (root / ".luaudocs" / "guide" / "pipeline" / "compiling.md").write_text(
                "# Compiling\n\n## Result\n",
                encoding="utf-8",
            )
            (root / "src").mkdir()
            (root / "src" / "Types.luau").write_text(
                "\n".join(
                    [
                        "--!strict",
                        "--[[",
                        "Public types.",
                        "",
                        "[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#result)",
                        "]]",
                        "local x = 1",
                        "--[[",
                        "Compile result.",
                        "",
                        "[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#result)",
                        "]]",
                        "export type CompileResult = {",
                        "\t--[[",
                        "\tMissing doc link on CompileResult method.",
                        "\t]]",
                        "\ttoProtoModule: (self: CompileResult) -> any,",
                        "}",
                        "return { x = x }",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )

            hits = self.mod.run_audit(root, require_dist=False)
            joined = "\n".join(hits)
            self.assertIn("add a blank line after module doc block `]]` so luaudocs attaches it to the module", joined)
            self.assertIn("method `CompileResult.toProtoModule` missing `[Open Documentation]` link", joined)

    def test_detects_unexposed_public_api_property_and_missing_ouro_md_entry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "luaudocs.toml").write_text('[source]\nentries = ["src"]\nexclude = []\n', encoding="utf-8")
            (root / ".luaudocs" / "guide" / "introduction").mkdir(parents=True)
            (root / ".luaudocs" / "guide" / "introduction" / "index.md").write_text(
                "# Intro\n\n## Overview\n",
                encoding="utf-8",
            )
            (root / ".luaudocs" / "api").mkdir(parents=True)
            (root / ".luaudocs" / "api" / "Ouro.md").write_text(
                "# Ouro\n\n### `Exposed`\n\n### `SubMod`\n",
                encoding="utf-8",
            )
            dist_intro = root / ".luaudocs" / ".vitepress" / "dist" / "guide" / "introduction"
            dist_intro.mkdir(parents=True)
            (dist_intro / "index.html").write_text('<h1 id="intro">Intro</h1><h2 id="overview">Overview</h2>', encoding="utf-8")
            (root / "src").mkdir()
            (root / "src" / "init.luau").write_text(
                "\n".join(
                    [
                        "--!strict",
                        "--[[",
                        "Root package.",
                        "",
                        "[Open Documentation](https://ouro.kohl.gg/guide/introduction/#overview)",
                        "]]",
                        "",
                        "--- @ignore",
                        "type PublicApi = {",
                        "\tExposed: number,",
                        "\tSubMod: typeof(require('./SubMod')),",
                        "\tHiddenProp: string,",
                        "\tMissingFromMd: boolean,",
                        "}",
                        "local package = {}",
                        "--[[",
                        "Exposed field.",
                        "",
                        "[Open Documentation](https://ouro.kohl.gg/guide/introduction/#overview)",
                        "]]",
                        "package.Exposed = 1",
                        "--[[",
                        "Present on package but missing from Ouro.md.",
                        "",
                        "[Open Documentation](https://ouro.kohl.gg/guide/introduction/#overview)",
                        "]]",
                        "package.MissingFromMd = true",
                        "return package",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )

            hits = self.mod.run_audit(root, require_dist=True)
            joined = "\n".join(hits)
            self.assertIn(
                "PublicApi property `HiddenProp` must be assigned on `package.HiddenProp` or typed `typeof(require(...))`",
                joined,
            )
            self.assertIn("PublicApi property `HiddenProp` missing from `.luaudocs/api/Ouro.md`", joined)
            self.assertIn("PublicApi property `MissingFromMd` missing from `.luaudocs/api/Ouro.md`", joined)
            self.assertNotIn("`Exposed`", joined)
            self.assertNotIn("`SubMod`", joined)

    def test_detects_triplicated_type_docblock_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "luaudocs.toml").write_text('[source]\nentries = ["src"]\nexclude = []\n', encoding="utf-8")
            (root / ".luaudocs" / "guide" / "introduction").mkdir(parents=True)
            (root / ".luaudocs" / "guide" / "introduction" / "index.md").write_text(
                "# Intro\n\n## Overview\n",
                encoding="utf-8",
            )
            (root / "src").mkdir()
            header = "\n".join(
                [
                    "--!strict",
                    "--[[",
                    "Module doc.",
                    "",
                    "[Open Documentation](https://ouro.kohl.gg/guide/introduction/#overview)",
                    "]]",
                    "",
                ]
            )
            canonical_doc = "\n".join(
                [
                    "--[[",
                    "Canonical type doc.",
                    "",
                    "[Open Documentation](https://ouro.kohl.gg/guide/introduction/#overview)",
                    "]]",
                ]
            )
            drifted_doc = "\n".join(
                [
                    "--[[",
                    "Drifted type doc.",
                    "",
                    "[Open Documentation](https://ouro.kohl.gg/guide/introduction/#overview)",
                    "]]",
                ]
            )
            (root / "src" / "Types.luau").write_text(
                header + canonical_doc + "\nexport type Alpha = number\n" + canonical_doc + "\nexport type Beta = string\nreturn {}\n",
                encoding="utf-8",
            )
            (root / "src" / "init.luau").write_text(
                header + drifted_doc + "\nexport type Alpha = number\nreturn {}\n",
                encoding="utf-8",
            )
            (root / "init.luau").write_text(
                header + canonical_doc + "\nexport type Alpha = number\n" + canonical_doc + "\nexport type Beta = string\nreturn {}\n",
                encoding="utf-8",
            )

            hits = self.mod.audit_type_docblock_parity(root)
            joined = "\n".join(hits)
            self.assertIn("src/init.luau:1: missing exported type `Beta`", joined)
            self.assertIn("docblock for `export type Alpha` drifted from `src/Types.luau:", joined)
            self.assertFalse(any(h.startswith("init.luau:") for h in hits))


if __name__ == "__main__":
    unittest.main()
