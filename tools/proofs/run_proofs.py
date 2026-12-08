#!/usr/bin/env python3
"""Run Ouro's zero-dependency formal invariant proof suite (Python + Luau interpreter & codegen)."""

from __future__ import annotations

import argparse
import pathlib
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import proof_codec
import proof_compiler
import proof_lexer_parser
import proof_vm_safety


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--luau", default="luau", help="Path to standalone luau binary")
    ap.add_argument("--skip-codegen", action="store_true", help="Skip luau --codegen run")
    args = ap.parse_args()

    started = time.monotonic()
    failures: list[str] = []
    passed = 0

    modules = [
        ("Codec & Static Verifier", proof_codec),
        ("Compiler & Folding", proof_compiler),
        ("VM Safety, Taint, Limits & Termination", proof_vm_safety),
        ("Lexer & Parser Bijection", proof_lexer_parser),
    ]

    for section, mod in modules:
        print(f"=== {section} ===", flush=True)
        for name, fn in mod.THEOREMS:
            try:
                msg = fn()
                print(f"  [PASS] {name}: {msg}", flush=True)
                passed += 1
            except AssertionError as exc:
                print(f"  [FAIL] {name}: {exc}", flush=True)
                failures.append(f"{name}: {exc}")

    # Run live Luau invariant harness in interpreter and --codegen modes
    modes = [("interpreter", [args.luau, str(HERE / "invariants.luau")])]
    if not args.skip_codegen:
        modes.append(("codegen", [args.luau, "--codegen", str(HERE / "invariants.luau")]))

    for label, cmd in modes:
        print(f"=== Live Luau Invariants ({label}) ===")
        proc = subprocess.run(cmd, cwd=ROOT, text=True, capture_output=True, timeout=120)
        if proc.stdout:
            for line in proc.stdout.splitlines():
                print(f"  {line}")
        if proc.returncode != 0:
            if proc.stderr:
                print(proc.stderr.strip())
            failures.append(f"Live Luau ({label}) exited with code {proc.returncode}")
        else:
            passed += 1

    elapsed = time.monotonic() - started
    print(f"\nPROOF SUITE: {passed} passed, {len(failures)} failed in {elapsed:.2f}s")
    if failures:
        for f in failures:
            print(f"  FAILURE: {f}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
