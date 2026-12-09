#!/usr/bin/env python3
"""Run sequential Ouro comparative benchmarks and regenerate comparison SVG charts.

Works standalone (measuring Ouro only), with explicit competitor paths, or with
`--fetch-deps` to cache the pinned Finu, Fiu, and LuauCeption artifacts automatically.
Stages temporary `@ouro`, `@finu`, `@fiu`, and `@lc` aliases in a temp directory so the
repository `.luaurc` remains untouched, and runs every measurement sequentially to
avoid CPU/cache contention.
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import json
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import tomllib
from typing import Any, Iterator
import urllib.request

import chart

ROOT = Path(__file__).resolve().parents[2]
BENCH_DIR = Path(__file__).resolve().parent
RUN_LUAU = BENCH_DIR / "run.luau"
DEFAULT_OUT = BENCH_DIR / "results.json"
DEFAULT_DEPS_CACHE = Path(tempfile.gettempdir()) / "ouro-bench-deps"

PINNED_FIN_SHA = "7ff8432c8f797947a3494d503ff17c098f4bbb0f"
PINNED_FIU_SHA = "fa1983d39f11f2b650b871d7a2d4e3b4c3e4ef2b"
PINNED_LC_VERSION = "0.654"


def _read_cpu_model() -> str:
    cpuinfo = Path("/proc/cpuinfo")
    if cpuinfo.is_file():
        for line in cpuinfo.read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.lower().startswith("model name"):
                _, _, rhs = line.partition(":")
                return rhs.strip()
    return platform.processor() or platform.machine()


def _luau_version() -> str:
    upstream = ROOT / "UPSTREAM.json"
    if upstream.is_file():
        data = json.loads(upstream.read_text(encoding="utf-8"))
        if isinstance(data.get("version"), str):
            return data["version"]
    return "0.749"


def _ouro_version() -> str:
    wally = ROOT / "wally.toml"
    if wally.is_file():
        data = tomllib.loads(wally.read_text(encoding="utf-8"))
        pkg = data.get("package")
        if isinstance(pkg, dict) and isinstance(pkg.get("version"), str):
            return pkg["version"]
    return "0.1.2"


def _download_file(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    req = urllib.request.Request(url, headers={"User-Agent": f"ouro-bench/{_ouro_version()}"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = resp.read()
    tmp = dest.with_suffix(dest.suffix + ".part")
    tmp.write_bytes(data)
    tmp.replace(dest)


def fetch_pinned_deps(cache_dir: Path = DEFAULT_DEPS_CACHE) -> tuple[Path, Path, Path]:
    """Download and cache pinned Finu, Fiu, and LuauCeption sources into `cache_dir`."""
    finu_dest = cache_dir / "fin" / "Finu" / "Source.luau"
    if not finu_dest.is_file():
        print(f"[deps] fetching Finu ({PINNED_FIN_SHA[:7]})...")
        _download_file(
            f"https://raw.githubusercontent.com/SovereignSatellite/Fin/{PINNED_FIN_SHA}/Finu/Source.luau",
            finu_dest,
        )

    fiu_dest = cache_dir / "fiu" / "Source.lua"
    if not fiu_dest.is_file():
        print(f"[deps] fetching Fiu ({PINNED_FIU_SHA[:7]})...")
        _download_file(
            f"https://raw.githubusercontent.com/rce-incorporated/Fiu/{PINNED_FIU_SHA}/Source.lua",
            fiu_dest,
        )

    lc_dir = cache_dir / "luauception"
    lc_parts = ("Full", "Compiler", "VM")
    if not all((lc_dir / f"{part}.luau").is_file() for part in lc_parts):
        print(f"[deps] fetching LuauCeption ({PINNED_LC_VERSION})...")
        lc_dir.mkdir(parents=True, exist_ok=True)
        for part in lc_parts:
            dest = lc_dir / f"{part}.luau"
            if not dest.is_file():
                _download_file(
                    f"https://github.com/RadiatedExodus/LuauCeption/releases/download/{PINNED_LC_VERSION}/Luau.LuauCeption.{part}.{PINNED_LC_VERSION}.luau",
                    dest,
                )

    return finu_dest, fiu_dest, lc_dir


def _run_luau(script: Path, flags: list[str], extra_args: list[str] | None = None, cwd: Path = ROOT) -> str:
    # Run from ROOT so tool shims (e.g. Rokit) find rokit.toml; Luau resolves
    # `.luaurc` aliases from the script's directory (`stage`), not `cwd`.
    cmd = ["luau", *flags, str(script)]
    if extra_args:
        cmd.extend(["-a", *extra_args])
    proc = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, check=False, timeout=600)
    if proc.returncode != 0:
        raise RuntimeError(
            f"command failed ({proc.returncode}): {' '.join(cmd)}\nstdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc.stdout


def _probe_cold_require(stage_dir: Path, flags: list[str], expr: str, samples: int = 3) -> float:
    probe = stage_dir / "_cold_probe.luau"
    probe.write_text(
        f"local t0 = os.clock()\n{expr}\nprint(string.format('%.6f', (os.clock() - t0) * 1000))\n",
        encoding="utf-8",
    )
    vals: list[float] = []
    for _ in range(samples):
        out = _run_luau(probe, flags).strip().splitlines()[-1]
        vals.append(float(out))
    vals.sort()
    return vals[len(vals) // 2]


def _measure_cold_requires(
    stage_dir: Path, flags: list[str], has_fiu: bool, has_lc: bool, has_finu: bool = False
) -> dict[str, Any]:
    ouro_root = _probe_cold_require(stage_dir, flags, 'local _ = require("@ouro")')

    inc_script = stage_dir / "_cold_ouro_steps.luau"
    inc_script.write_text(
        """
local t0 = os.clock(); local Ouro = require("@ouro"); local rootMs = (os.clock() - t0) * 1000
local t1 = os.clock(); local _ = Ouro.VM; local vmMs = (os.clock() - t1) * 1000
local t2 = os.clock(); local _ = Ouro.parse("return 1"); local parseMs = (os.clock() - t2) * 1000
local t3 = os.clock(); local _ = Ouro.Compiler; local compMs = (os.clock() - t3) * 1000
print(string.format("%.6f %.6f %.6f %.6f", rootMs, vmMs, parseMs, compMs))
""".strip()
        + "\n",
        encoding="utf-8",
    )
    root_samples: list[float] = []
    vm_samples: list[float] = []
    parse_samples: list[float] = []
    comp_samples: list[float] = []
    for _ in range(3):
        parts = [float(x) for x in _run_luau(inc_script, flags).strip().splitlines()[-1].split()]
        root_samples.append(parts[0])
        vm_samples.append(parts[1])
        parse_samples.append(parts[2])
        comp_samples.append(parts[3])
    for s in (root_samples, vm_samples, parse_samples, comp_samples):
        s.sort()

    res: dict[str, Any] = {
        "ouro_root_ms": round(ouro_root, 3),
        "ouro_vm_ms": round(vm_samples[1], 3),
        "ouro_parser_ms": round(parse_samples[1], 3),
        "ouro_compiler_ms": round(comp_samples[1], 3),
        "ouro_total_ms": round(root_samples[1] + vm_samples[1] + parse_samples[1] + comp_samples[1], 3),
    }
    if has_finu:
        res["finu_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@finu")'), 3)
    if has_fiu:
        res["fiu_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@fiu")'), 3)
    if has_lc:
        res["luauception_full_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@lc/Full")'), 3)
        res["luauception_compiler_ms"] = round(
            _probe_cold_require(stage_dir, flags, 'local _ = require("@lc/Compiler")'), 3
        )
        res["luauception_vm_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@lc/VM")'), 3)
    return res


def _footprint(
    fiu_path: Path | None, lc_dir: Path | None, finu_path: Path | None = None
) -> dict[str, Any]:
    src_files = sorted((ROOT / "src").rglob("*.luau"))
    src_bytes = sum(p.stat().st_size for p in src_files)
    fp: dict[str, Any] = {
        "ouro": {
            "files": len(src_files),
            "bytes": src_bytes,
        }
    }
    if finu_path is not None and finu_path.is_file():
        fp["finu"] = {"files": 1, "bytes": finu_path.stat().st_size}
    if fiu_path is not None and fiu_path.is_file():
        fp["fiu"] = {"files": 1, "bytes": fiu_path.stat().st_size}
    if lc_dir is not None and lc_dir.is_dir():
        full = lc_dir / "Full.luau"
        comp = lc_dir / "Compiler.luau"
        vm = lc_dir / "VM.luau"
        fp["luauception"] = {
            "full_bytes": full.stat().st_size if full.is_file() else None,
            "compiler_bytes": comp.stat().st_size if comp.is_file() else None,
            "vm_bytes": vm.stat().st_size if vm.is_file() else None,
        }
    return fp


def _resolve_inputs(
    fiu_path: Path | None, lc_dir: Path | None, finu_path: Path | None = None
) -> tuple[Path | None, Path | None, Path | None]:
    fiu_file: Path | None = None
    if fiu_path is not None:
        if not fiu_path.exists():
            raise FileNotFoundError(f"Fiu source not found: {fiu_path}")
        if fiu_path.is_dir():
            fiu_file = fiu_path / "Source.lua"
            if not fiu_file.is_file():
                fiu_file = fiu_path / "Source.luau"
        else:
            fiu_file = fiu_path
        if not fiu_file.is_file():
            raise FileNotFoundError(f"Fiu source file not found: {fiu_file}")
    finu_file: Path | None = None
    if finu_path is not None:
        if not finu_path.exists():
            raise FileNotFoundError(f"Finu source not found: {finu_path}")
        if finu_path.is_dir():
            finu_file = finu_path / "Source.luau"
            if not finu_file.is_file():
                finu_file = finu_path / "Finu" / "Source.luau"
        else:
            finu_file = finu_path
        if not finu_file.is_file():
            raise FileNotFoundError(f"Finu source file not found: {finu_file}")
    if lc_dir is not None and not lc_dir.is_dir():
        raise FileNotFoundError(f"LuauCeption directory not found: {lc_dir}")
    return fiu_file, lc_dir, finu_file


@contextmanager
def _staged_workspace(
    fiu_file: Path | None, lc_dir: Path | None, finu_file: Path | None = None
) -> Iterator[tuple[Path, Path]]:
    with tempfile.TemporaryDirectory(prefix="ouro-bench-") as tmp:
        stage = Path(tmp)
        aliases: dict[str, str] = {"ouro": str(ROOT)}
        if finu_file is not None:
            aliases["finu"] = str(finu_file)
        if fiu_file is not None:
            aliases["fiu"] = str(fiu_file)
        if lc_dir is not None:
            aliases["lc"] = str(lc_dir)

        (stage / ".luaurc").write_text(json.dumps({"aliases": aliases}, indent=2), encoding="utf-8")
        staged_run = stage / "run.luau"
        shutil.copy2(RUN_LUAU, staged_run)
        yield stage, staged_run


def _check_competitors(
    payload: dict[str, Any], expect_fiu: bool, expect_lc: bool, expect_finu: bool = False
) -> None:
    comps = payload.get("competitors") or {}
    if expect_finu and not comps.get("finu"):
        raise RuntimeError("Finu was requested (--finu) but failed to load in Luau")
    if expect_fiu and not comps.get("fiu"):
        raise RuntimeError("Fiu was requested (--fiu) but failed to load in Luau")
    if expect_lc and not comps.get("luauception"):
        raise RuntimeError("LuauCeption was requested (--luauception) but failed to load in Luau")


def format_comparison(baseline: dict[str, Any], current: dict[str, Any]) -> str:
    """Format a before-vs-after p50 delta report comparing Ouro timings across modes."""
    lines: list[str] = []
    for mode_key in ("codegen", "interp"):
        b_mode = baseline.get("modes", {}).get(mode_key)
        c_mode = current.get("modes", {}).get(mode_key)
        if not isinstance(b_mode, dict) or not isinstance(c_mode, dict):
            continue
        lines.append(f"=== {mode_key.upper()} DELTA (current vs baseline) ===")
        lines.append(
            f"{'workload':<18} | {'ouro before':>11} -> {'ouro after':>10} {'delta':>8} | "
            f"{'guard before':>12} -> {'guard after':>11} {'delta':>8}"
        )
        b_vm = {r["name"]: r for r in b_mode.get("vm", [])}
        for row in c_mode.get("vm", []):
            name = row["name"]
            brow = b_vm.get(name)
            if not brow:
                continue
            bo = float(brow["ouro"]["p50Ms"])
            co = float(row["ouro"]["p50Ms"])
            do = (co - bo) / max(bo, 1e-9) * 100.0
            bg = float(brow["ouro_guarded"]["p50Ms"])
            cg = float(row["ouro_guarded"]["p50Ms"])
            dg = (cg - bg) / max(bg, 1e-9) * 100.0
            lines.append(
                f"{name:<18} | {bo:>8.3f} ms -> {co:>7.3f} ms {do:>+7.1f}% | "
                f"{bg:>9.3f} ms -> {cg:>8.3f} ms {dg:>+7.1f}%"
            )

        b_comp = {r["name"]: r for r in b_mode.get("compile", [])}
        comp_lines: list[str] = []
        for row in c_mode.get("compile", []):
            name = row["name"]
            brow = b_comp.get(name)
            if not brow:
                continue
            bo = float(brow["ouro"]["p50Ms"])
            co = float(row["ouro"]["p50Ms"])
            do = (co - bo) / max(bo, 1e-9) * 100.0
            comp_lines.append(f"{name:<18} | {bo:>8.3f} ms -> {co:>7.3f} ms {do:>+7.1f}%")
        if comp_lines:
            lines.append("-- O2 compilation --")
            lines.extend(comp_lines)
        lines.append("")
    return "\n".join(lines).rstrip()


def verify_suite(fiu_path: Path | None, lc_dir: Path | None, finu_path: Path | None = None) -> None:
    fiu_file, lc_resolved, finu_file = _resolve_inputs(fiu_path, lc_dir, finu_path)
    with _staged_workspace(fiu_file, lc_resolved, finu_file) as (stage, staged_run):
        for mode_key, flags in (
            ("codegen", ["--codegen", "-O2"]),
            ("interp", ["-O2"]),
        ):
            print(f"[verify] checking {mode_key} ({' '.join(flags)})...")
            raw = _run_luau(staged_run, flags, ["--verify", "--json"])
            payload = json.loads(raw.strip().splitlines()[-1])
            if payload.get("status") != "ok":
                raise RuntimeError(f"verification failed for {mode_key}: {payload}")
            _check_competitors(payload, fiu_file is not None, lc_resolved is not None, finu_file is not None)
            print(f"[verify] {mode_key} ok: {json.dumps(payload['checked'])}")


def run_suite(
    fiu_path: Path | None,
    lc_dir: Path | None,
    fiu_ref: str = PINNED_FIU_SHA[:7],
    lc_version: str = PINNED_LC_VERSION,
    finu_path: Path | None = None,
    finu_ref: str = PINNED_FIN_SHA[:7],
) -> dict[str, Any]:
    fiu_file, lc_resolved, finu_file = _resolve_inputs(fiu_path, lc_dir, finu_path)

    with _staged_workspace(fiu_file, lc_resolved, finu_file) as (stage, staged_run):
        modes: dict[str, Any] = {}
        for mode_key, flags in (
            ("codegen", ["--codegen", "-O2"]),
            ("interp", ["-O2"]),
        ):
            print(f"[bench] measuring {mode_key} ({' '.join(flags)})...")
            cold = _measure_cold_requires(
                stage,
                flags,
                has_fiu=fiu_file is not None,
                has_lc=lc_resolved is not None,
                has_finu=finu_file is not None,
            )
            raw = _run_luau(staged_run, flags, ["--json"])
            suite_data = json.loads(raw.strip().splitlines()[-1])
            _check_competitors(suite_data, fiu_file is not None, lc_resolved is not None, finu_file is not None)
            suite_data["cold_require"] = cold
            modes[mode_key] = suite_data

    return {
        "meta": {
            "generated_at": datetime.now(timezone.utc).isoformat(),
            "luau_version": _luau_version(),
            "ouro_version": _ouro_version(),
            "finu_ref": finu_ref,
            "fiu_label": "fast",
            "fiu_ref": fiu_ref,
            "luauception_version": lc_version,
            "cpu": _read_cpu_model(),
            "os": f"{platform.system()} {platform.machine()}",
            "instruction_limit_guarded": 50_000_000,
            "footprint": _footprint(fiu_file, lc_resolved, finu_file),
        },
        "modes": modes,
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--finu", type=Path, help="Path to Finu Source.luau, Finu directory, or Fin repo root")
    ap.add_argument("--fiu", type=Path, help="Path to Fiu Source.lua/luau (or directory containing it)")
    ap.add_argument("--luauception", type=Path, help="Path to extracted LuauCeption directory (Full.luau, Compiler.luau, VM.luau)")
    ap.add_argument(
        "--fetch-deps",
        nargs="?",
        const=DEFAULT_DEPS_CACHE,
        type=Path,
        help=f"Download and cache pinned Finu, Fiu, and LuauCeption sources (default: {DEFAULT_DEPS_CACHE})",
    )
    ap.add_argument("--finu-ref", default=PINNED_FIN_SHA[:7], help="Pinned Fin commit/ref label for metadata")
    ap.add_argument("--fiu-ref", default=PINNED_FIU_SHA[:7], help="Pinned Fiu commit/ref label for metadata")
    ap.add_argument("--lc-version", default=PINNED_LC_VERSION, help="Pinned LuauCeption version for metadata")
    ap.add_argument("--verify", action="store_true", help="Verify parity and correctness without running timings")
    ap.add_argument("--compare", type=Path, help="Compare output against a baseline results.json file")
    ap.add_argument("--compare-only", action="store_true", help="Only print comparison between --compare and --out without running benchmarks")
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT, help="Output JSON results path")
    ap.add_argument("--out-dir", type=Path, default=BENCH_DIR, help="Output directory for generated SVG charts")
    ap.add_argument("--no-chart", action="store_true", help="Skip regenerating SVG charts")
    args = ap.parse_args()

    if args.compare_only:
        if not args.compare:
            ap.error("--compare-only requires --compare <baseline.json>")
        baseline = json.loads(args.compare.read_text(encoding="utf-8"))
        current = json.loads(args.out.read_text(encoding="utf-8"))
        print(format_comparison(baseline, current))
        return

    finu_path, fiu_path, lc_path = args.finu, args.fiu, args.luauception
    if args.fetch_deps is not None:
        fetched_finu, fetched_fiu, fetched_lc = fetch_pinned_deps(args.fetch_deps)
        finu_path = finu_path or fetched_finu
        fiu_path = fiu_path or fetched_fiu
        lc_path = lc_path or fetched_lc

    if args.verify:
        verify_suite(fiu_path, lc_path, finu_path=finu_path)
        return

    results = run_suite(
        fiu_path,
        lc_path,
        fiu_ref=args.fiu_ref,
        lc_version=args.lc_version,
        finu_path=finu_path,
        finu_ref=args.finu_ref,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    print(f"wrote {args.out}")

    if args.compare is not None and args.compare.is_file():
        baseline = json.loads(args.compare.read_text(encoding="utf-8"))
        print()
        print(format_comparison(baseline, results))

    if not args.no_chart:
        chart.render_all(results_path=args.out, out_dir=args.out_dir)


if __name__ == "__main__":
    main()
