from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "tools" / "verify_doc_snippets.py"


def load_module():
    spec = importlib.util.spec_from_file_location("verify_doc_snippets", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    import sys

    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


class VerifyDocSnippetsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mod = load_module()

    def test_extract_snippets_and_parse_only_flags(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            md = Path(tmp) / "sample.md"
            md.write_text(
                "\n".join(
                    [
                        "# Sample",
                        "",
                        "```luau",
                        'local Ouro = require("./ouro")',
                        "assert(Ouro.version ~= '')",
                        "```",
                        "",
                        "<!-- doc:parse-only -->",
                        "```luau",
                        "local x: number = 1",
                        "```",
                        "",
                        "```luau parse-only",
                        "local y: string = 'ok'",
                        "```",
                        "",
                        "```bash",
                        "echo ignored",
                        "```",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            snips = self.mod.extract_snippets(md)
            self.assertEqual(len(snips), 3)
            self.assertFalse(snips[0].parse_only)
            self.assertTrue(snips[1].parse_only)
            self.assertTrue(snips[2].parse_only)
            rewritten = self.mod.rewrite_snippet_code(snips[0].code)
            self.assertTrue(rewritten.startswith("--!strict\n"))
            self.assertIn('require("@ouro")', rewritten)

    def test_extract_snippets_rejects_unclosed_fence(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            md = Path(tmp) / "broken.md"
            md.write_text("```luau\nlocal x = 1\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                self.mod.extract_snippets(md)

    def test_discover_markdown_files_finds_repo_docs(self) -> None:
        files = self.mod.discover_markdown_files(REPO_ROOT)
        rels = {p.relative_to(REPO_ROOT).as_posix() for p in files}
        self.assertIn("README.md", rels)
        self.assertIn(".luaudocs/index.md", rels)
        self.assertIn(".luaudocs/guide/cookbook/untrusted-scripts.md", rels)

    def test_extract_luau_doc_snippets_and_discover_public_luau(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            luau_file = Path(tmp) / "Sample.luau"
            luau_file.write_text(
                "\n".join(
                    [
                        "--!strict",
                        "--[[",
                        "Header.",
                        "",
                        "```luau",
                        'local Ouro = require("./ouro")',
                        "assert(Ouro.version ~= '')",
                        "```",
                        "]]",
                        "local t = {",
                        "\t--[[",
                        "\tIndented example.",
                        "",
                        "\t```luau parse-only",
                        "\tlocal x: number = 1",
                        "\t```",
                        "\t]]",
                        "\tfn = function() end,",
                        "}",
                        "return t",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            snips = self.mod.extract_luau_doc_snippets(luau_file)
            self.assertEqual(len(snips), 2)
            self.assertFalse(snips[0].parse_only)
            self.assertTrue(snips[1].parse_only)
            self.assertEqual(snips[1].code, "local x: number = 1\n")

        public_files = self.mod.discover_luau_doc_files(REPO_ROOT)
        rels = {p.relative_to(REPO_ROOT).as_posix() for p in public_files}
        self.assertIn("init.luau", rels)
        self.assertIn("src/init.luau", rels)
        self.assertIn("src/Bytecode.luau", rels)
        self.assertNotIn("src/Internal/Arena.luau", rels)

    def test_deduplicates_identical_luau_doc_snippets_per_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            luau_file = Path(tmp) / "Dup.luau"
            luau_file.write_text(
                "\n".join(
                    [
                        "--!strict",
                        "type PublicApi = {",
                        "\t--[[",
                        "\tFirst copy (parse-only).",
                        "",
                        "\t```luau parse-only",
                        "\tlocal x = 1 + 1",
                        "\tassert(x == 2)",
                        "\t```",
                        "\t]]",
                        "\trun: () -> (),",
                        "}",
                        "--[[",
                        "Second copy (executable).",
                        "",
                        "```luau",
                        "local x = 1 + 1",
                        "assert(x == 2)",
                        "```",
                        "]]",
                        "local function run() end",
                        "--[[",
                        "Third copy (exact duplicate).",
                        "",
                        "```luau",
                        "local x = 1 + 1",
                        "assert(x == 2)",
                        "```",
                        "]]",
                        "return { run = run }",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            snips = self.mod.extract_luau_doc_snippets(luau_file)
            self.assertEqual(len(snips), 1)
            self.assertFalse(snips[0].parse_only)
            self.assertEqual(snips[0].code, "local x = 1 + 1\nassert(x == 2)\n")

        init_snips = self.mod.extract_luau_doc_snippets(REPO_ROOT / "src" / "init.luau")
        self.assertEqual(len(init_snips), len({s.code for s in init_snips}))


if __name__ == "__main__":
    unittest.main()
