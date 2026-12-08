#!/usr/bin/env python3
"""Run Ouro's full local verification pipeline (lint, tests, coverage, proofs, docs, tools)."""

from __future__ import annotations

import argparse
import contextlib
import pathlib
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]


def _run(label: str, cmd: list[str]) -> None:
    print(f"\n==> {label}: {' '.join(cmd)}", flush=True)
    res = subprocess.run(cmd, cwd=ROOT, timeout=600)
    if res.returncode != 0:
        raise SystemExit(res.returncode)


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--luau", default="luau", help="Path to standalone luau binary")
    ap.add_argument("--with-oracle", action="store_true", help="Also run tools/check.py differential & conformance suite")
    ap.add_argument("--upstream", type=pathlib.Path, help="Pinned upstream Luau source checkout for tools/check.py")
    ap.add_argument("--build-dir", type=pathlib.Path, help="Build directory forwarded to tools/check.py")
    ap.add_argument("--report-dir", type=pathlib.Path, help="Differential report output directory forwarded to tools/check.py")
    ap.add_argument("--skip-luaudocs", action="store_true", help="Skip npx luaudocs checks")
    return ap


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)

    started = time.monotonic()
    _run("Python tool tests", [sys.executable, "-m", "unittest", "discover", "-s", "tools/tests", "-v"])
    _run("sert lint", [sys.executable, "tools/sert.py", "lint"])
    _run("sert run --coverage", [sys.executable, "tools/sert.py", "run", "--coverage", "--compact"])
    _run("sert coverage", [sys.executable, "tools/sert.py", "coverage"])
    _run("sert audit", [sys.executable, "tools/sert.py", "audit"])
    _run("Luau codegen suite", [args.luau, "--codegen", "tests/run.luau", "-a", "--compact"])
    _run("Type API probe", [args.luau, "tests/types/Api.luau"])
    _run("Formal invariant proofs", [sys.executable, "tools/proofs/run_proofs.py", "--luau", args.luau])
    _run("API doc audit", [sys.executable, "tools/audit_docs.py"])
    _run("Doc snippet verification", [sys.executable, "tools/verify_doc_snippets.py"])
    if not args.skip_luaudocs:
        _run("LuauDocs & llms.txt check", ["npx", "--yes", "luaudocs@0.6.2", "check"])
    if args.with_oracle:
        with contextlib.ExitStack() as stack:
            upstream_dir = args.upstream
            if upstream_dir is None:
                tmp_dir = pathlib.Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="ouro-upstream-")))
                upstream_dir = tmp_dir / "luau"
                _run(
                    "Fetch pinned upstream Luau",
                    [sys.executable, "tools/fetch_upstream.py", "--output", str(upstream_dir)],
                )
            check_cmd = [
                sys.executable,
                "tools/check.py",
                "--luau",
                args.luau,
                "--upstream",
                str(upstream_dir),
            ]
            if args.build_dir is not None:
                check_cmd.extend(["--build-dir", str(args.build_dir)])
            if args.report_dir is not None:
                check_cmd.extend(["--report-dir", str(args.report_dir)])
            _run("Differential & conformance oracle", check_cmd)

    print(f"\nALL CHECKS PASSED in {time.monotonic() - started:.2f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
