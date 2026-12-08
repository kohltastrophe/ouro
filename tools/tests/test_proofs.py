import importlib.util
import pathlib
import sys
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "proofs"))

import proof_codec
import proof_compiler
import proof_lexer_parser
import proof_vm_safety
import run_proofs


def _load_verify_module():
    spec = importlib.util.spec_from_file_location("ouro_verify", ROOT / "tools" / "verify.py")
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


class ProofSuiteTests(unittest.TestCase):
    def test_all_symbolic_theorems_pass(self) -> None:
        for mod in (proof_codec, proof_compiler, proof_vm_safety, proof_lexer_parser):
            for name, fn in mod.THEOREMS:
                with self.subTest(theorem=name):
                    verdict = fn()
                    self.assertTrue(verdict.startswith(("QED", "VERIFIED")), verdict)

    def test_invariants_script_exists(self) -> None:
        inv = ROOT / "tools" / "proofs" / "invariants.luau"
        self.assertTrue(inv.is_file())
        self.assertTrue(callable(run_proofs.main))


class VerifyCliTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.verify = _load_verify_module()

    def test_with_oracle_fetches_upstream_when_omitted_and_forwards_flags(self) -> None:
        cmds: list[list[str]] = []

        def fake_run(cmd, **_kwargs):
            cmds.append(list(cmd))
            return mock.Mock(returncode=0)

        with mock.patch.object(self.verify.subprocess, "run", side_effect=fake_run):
            rc = self.verify.main(
                [
                    "--luau",
                    "/opt/luau",
                    "--skip-luaudocs",
                    "--with-oracle",
                    "--build-dir",
                    "/tmp/ouro-b",
                    "--report-dir",
                    "/tmp/ouro-r",
                ]
            )
        self.assertEqual(rc, 0)
        fetch_cmds = [c for c in cmds if "tools/fetch_upstream.py" in c]
        check_cmds = [c for c in cmds if "tools/check.py" in c]
        self.assertEqual(len(fetch_cmds), 1)
        self.assertEqual(len(check_cmds), 1)

        out_idx = fetch_cmds[0].index("--output") + 1
        fetched_path = fetch_cmds[0][out_idx]
        self.assertTrue(fetched_path.endswith("/luau"))
        self.assertEqual(
            check_cmds[0],
            [
                sys.executable,
                "tools/check.py",
                "--luau",
                "/opt/luau",
                "--upstream",
                fetched_path,
                "--build-dir",
                "/tmp/ouro-b",
                "--report-dir",
                "/tmp/ouro-r",
            ],
        )

    def test_with_oracle_uses_explicit_upstream_without_fetching(self) -> None:
        cmds: list[list[str]] = []

        def fake_run(cmd, **_kwargs):
            cmds.append(list(cmd))
            return mock.Mock(returncode=0)

        with mock.patch.object(self.verify.subprocess, "run", side_effect=fake_run):
            rc = self.verify.main(
                [
                    "--skip-luaudocs",
                    "--with-oracle",
                    "--upstream",
                    "/tmp/pinned-luau",
                ]
            )
        self.assertEqual(rc, 0)
        self.assertFalse(any("tools/fetch_upstream.py" in c for c in cmds))
        check_cmds = [c for c in cmds if "tools/check.py" in c]
        self.assertEqual(len(check_cmds), 1)
        self.assertEqual(
            check_cmds[0],
            [
                sys.executable,
                "tools/check.py",
                "--luau",
                "luau",
                "--upstream",
                "/tmp/pinned-luau",
            ],
        )


if __name__ == "__main__":
    unittest.main()
