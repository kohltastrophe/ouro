#!/usr/bin/env python3
"""Run sequential Ouro comparative benchmarks and regenerate comparison SVG charts.

Measures Interpreter (`-O2`) FIRST and Native Codegen (`--codegen -O2`) SECOND across
9 workload categories (~186 workloads), 18 semantic anti-gaming perturbation pairs,
real-source + synthetic O2 compilation, and cold startup.

Supports standalone Ouro runs, explicit competitor paths, or `--fetch-deps` to cache
pinned LuauCompila, Finu, and LuauCeption sources automatically.
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import io
import json
import math
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import tarfile
import tempfile
import tomllib
from typing import Any, Iterator
import urllib.request

import chart

ROOT = Path(__file__).resolve().parents[2]
BENCH_DIR = Path(__file__).resolve().parent
RUN_LUAU = BENCH_DIR / "run.luau"
WORKLOADS_DIR = BENCH_DIR / "workloads"
DEFAULT_OUT = BENCH_DIR / "results.json"
DEFAULT_DEPS_CACHE = Path(tempfile.gettempdir()) / "ouro-bench-deps"

PINNED_LUAUCOMPILA_SHA = "7bdfafcfb78f8439993d0b8fc1672b73577b209d"
PINNED_FIN_SHA = "7ff8432c8f797947a3494d503ff17c098f4bbb0f"
PINNED_LC_VERSION = "0.654"

REAL_COMPILE_CORPORA: tuple[tuple[str, str], ...] = (
    ("src/Internal/Lexer.luau", "Ouro Lexer.luau"),
    ("src/Internal/Parser.luau", "Ouro Parser.luau"),
    ("src/VM/Internal/DirectBlocks.luau", "Ouro DirectBlocks.luau"),
    ("src/Internal/Compiler.luau", "Ouro Compiler.luau"),
)

MODE_SEQUENCE: tuple[tuple[str, list[str]], ...] = (
    ("interp", ["-O2"]),
    ("codegen", ["--codegen", "-O2"]),
)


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
    return "0.750"


def _ouro_version() -> str:
    wally = ROOT / "wally.toml"
    if wally.is_file():
        data = tomllib.loads(wally.read_text(encoding="utf-8"))
        pkg = data.get("package")
        if isinstance(pkg, dict) and isinstance(pkg.get("version"), str):
            return pkg["version"]
    return "0.3.0"


def _download_bytes(url: str) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": f"ouro-bench/{_ouro_version()}"})
    with urllib.request.urlopen(req, timeout=90) as resp:
        return resp.read()


def _download_file(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    data = _download_bytes(url)
    tmp = dest.with_suffix(dest.suffix + ".part")
    tmp.write_bytes(data)
    tmp.replace(dest)


def fetch_pinned_deps(cache_dir: Path = DEFAULT_DEPS_CACHE) -> tuple[Path, Path, Path]:
    """Download and cache pinned LuauCompila, Finu, and LuauCeption sources into `cache_dir`."""
    compila_src = cache_dir / "luaucompila" / "Source"
    if not (compila_src / "init.luau").is_file() or not (compila_src / "BakedVM" / "init.luau").is_file():
        print(f"[deps] fetching LuauCompila ({PINNED_LUAUCOMPILA_SHA[:7]})...")
        tar_bytes = _download_bytes(
            f"https://codeload.github.com/vantoanvh/LuauCompila/tar.gz/{PINNED_LUAUCOMPILA_SHA}"
        )
        dest_root = cache_dir / "luaucompila"
        dest_root.mkdir(parents=True, exist_ok=True)
        with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:gz") as tf:
            for member in tf.getmembers():
                if not member.isfile():
                    continue
                parts = Path(member.name).parts
                if len(parts) < 3 or parts[1] != "Source":
                    continue
                rel = Path(*parts[1:])
                if rel.is_absolute() or ".." in rel.parts:
                    continue
                out_path = dest_root / rel
                out_path.parent.mkdir(parents=True, exist_ok=True)
                extracted = tf.extractfile(member)
                if extracted is not None:
                    out_path.write_bytes(extracted.read())

    finu_dest = cache_dir / "fin" / "Finu" / "Source.luau"
    if not finu_dest.is_file():
        print(f"[deps] fetching Finu ({PINNED_FIN_SHA[:7]})...")
        _download_file(
            f"https://raw.githubusercontent.com/SovereignSatellite/Fin/{PINNED_FIN_SHA}/Finu/Source.luau",
            finu_dest,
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

    return compila_src, finu_dest, lc_dir


def _run_luau(script: Path, flags: list[str], extra_args: list[str] | None = None, cwd: Path = ROOT) -> str:
    cmd = ["luau", *flags, str(script)]
    if extra_args:
        cmd.extend(["-a", *extra_args])
    attempts = 4 if "--codegen" in flags else 1
    proc: subprocess.CompletedProcess[str] | None = None
    for attempt in range(attempts):
        proc = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, check=False, timeout=900)
        if proc.returncode == 0:
            return proc.stdout
        # Upstream Luau --codegen occasionally fails silently (rc=1, empty stdout/stderr) on huge files due to ASLR mmap placement.
        if not (proc.returncode == 1 and not proc.stdout and not proc.stderr and attempt + 1 < attempts):
            break
    assert proc is not None
    raise RuntimeError(
        f"command failed ({proc.returncode}): {' '.join(cmd)}\nstdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
    )


def _luau_escape_bytes(raw: bytes) -> str:
    return '"' + "".join(f"\\{b:03d}" for b in raw) + '"'


def _compile_with_host_luau_compile(src: str, tmp_dir: Path) -> bytes | None:
    if shutil.which("luau-compile") is None:
        return None
    src_file = tmp_dir / "_src.luau"
    src_file.write_text(src, encoding="utf-8")
    proc = subprocess.run(
        ["luau-compile", "--binary", "-O2", "-g1", "--fflags=false", str(src_file)],
        cwd=ROOT,
        capture_output=True,
        check=False,
        timeout=60,
    )
    if proc.returncode != 0 or not proc.stdout or proc.stdout[0] == 0:
        return None
    return proc.stdout


def _stage_bench_inputs(stage: Path, use_host_compile: bool = True) -> None:
    """Emit `_bench_inputs.luau` with real Ouro source modules and shared 0.750 reference bytecodes."""
    # Extract workload sources by asking Luau to dump them cleanly as JSON
    dumper = stage / "_dump_workloads.luau"
    dumper.write_text(
        """
local W = require("./workloads")
local function esc(s)
	return (s:gsub('[%c\\\\"]', function(c)
		if c == "\\\\" then return "\\\\\\\\"
		elseif c == '"' then return '\\\\"'
		elseif c == "\\n" then return "\\\\n"
		elseif c == "\\r" then return "\\\\r"
		elseif c == "\\t" then return "\\\\t"
		end
		return string.format("\\\\u%04x", string.byte(c))
	end))
end
local parts = {}
for _, w in W.workloads do
	table.insert(parts, '{"id":"' .. esc(w.id) .. '","src":"' .. esc(w.src) .. '"}')
end
for _, p in W.perturbations do
	table.insert(parts, '{"id":"' .. esc(p.id .. ":base") .. '","src":"' .. esc(p.base) .. '"}')
	table.insert(parts, '{"id":"' .. esc(p.id .. ":perturbed") .. '","src":"' .. esc(p.perturbed) .. '"}')
end
print("[" .. table.concat(parts, ",") .. "]")
""".strip()
        + "\n",
        encoding="utf-8",
    )
    raw = _run_luau(dumper, ["-O2"]).strip().splitlines()[-1]
    dumper.unlink(missing_ok=True)
    items = json.loads(raw)

    runtime_unit = "do local x=1; local function f(y) return x+y end; x=f(x); if x>1 then x+=1 end end\n"
    types_unit = "type Item<T,U...> = {value:T,call:(T,U...)->(T,U...)}\n"

    def make_corpus(unit: str, target_bytes: int) -> str:
        reps = max(1, (target_bytes - 3) // len(unit))
        s = unit * reps
        if len(s) < target_bytes:
            s += "--" + ("x" * (target_bytes - len(s) - 3)) + "\n"
        return s

    extra_sources = [
        ("cold-load-run", "local s = 0; for i = 1, 1000 do s += i end; return s"),
        ("compile:tiny-120B", "local s = 0; for i = 1, 100 do s += i * 2 end; return s\n"),
        ("compile:runtime-10KiB", make_corpus(runtime_unit, 10 * 1024)),
        ("compile:runtime-50KiB", make_corpus(runtime_unit, 50 * 1024)),
        ("compile:types-50KiB", make_corpus(types_unit, 50 * 1024)),
    ]
    for cid, csrc in extra_sources:
        items.append({"id": cid, "src": csrc})

    can_host = use_host_compile and shutil.which("luau-compile") is not None
    bc_entries: list[str] = []
    if can_host:
        for item in items:
            bc = _compile_with_host_luau_compile(item["src"], stage)
            if bc is not None:
                bc_entries.append(f'[{_luau_escape_bytes(item["id"].encode("utf-8"))}] = {_luau_escape_bytes(bc)},')

    real_entries: list[str] = []
    for rel, desc in REAL_COMPILE_CORPORA:
        path = ROOT / rel
        if not path.is_file():
            continue
        src_bytes = path.read_bytes()
        src_text = src_bytes.decode("utf-8")
        ref_bc = _compile_with_host_luau_compile(src_text, stage) if can_host else None
        ref_expr = _luau_escape_bytes(ref_bc) if ref_bc is not None else "nil"
        real_entries.append(
            "{\n"
            f'\tname = {_luau_escape_bytes(rel.encode("utf-8"))},\n'
            f'\tdesc = {_luau_escape_bytes(desc.encode("utf-8"))},\n'
            f"\tsrc = {_luau_escape_bytes(src_bytes)},\n"
            f"\trefBc = {ref_expr},\n"
            "},"
        )

    out = [
        "-- Generated staged benchmark inputs (real Ouro sources + 0.750 reference bytecodes).",
        "return {",
        "\trefBytecodes = {",
        *("\t\t" + line for line in bc_entries),
        "\t},",
        "\trealCorpora = {",
        *("\t\t" + line for line in real_entries),
        "\t},",
        "}",
    ]
    (stage / "_bench_inputs.luau").write_text("\n".join(out) + "\n", encoding="utf-8")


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
    stage_dir: Path,
    flags: list[str],
    has_compila: bool = False,
    has_compila_baked: bool = False,
    has_finu: bool = False,
    has_lc: bool = False,
) -> dict[str, Any]:
    ouro_root = _probe_cold_require(stage_dir, flags, 'local _ = require("@ouro")')
    ouro_vm_req = _probe_cold_require(
        stage_dir,
        flags,
        (
            'local Ouro = require("@ouro"); local _ = Ouro.VM; '
            'local _ = require("@ouro/src/VM/Internal/Verifier"); '
            'local _ = require("@ouro/src/VM/Internal/Direct"); '
            'local _ = require("@ouro/src/VM/Internal/DirectBlocks")'
        ),
    )

    inc_script = stage_dir / "_cold_ouro_steps.luau"
    # Precompile a minimal bytecode chunk once so `ouro_vm_ms` measures real first-load startup
    # (Verifier + Direct + DirectBlocks via VM.loadBytecode), separate from pure require-only `ouro_vm_require_ms`.
    min_bc_bytes = _compile_with_host_luau_compile("return 1\n", stage_dir)
    if min_bc_bytes is not None:
        min_bc_lit = "".join(f"\\{b:03d}" for b in min_bc_bytes)
        vm_init_stmt = f'local _ = Ouro.VM.loadBytecode("{min_bc_lit}")'
    else:
        vm_init_stmt = 'local _ = Ouro.VM; local _ = require("@ouro/src/VM/Internal/Verifier"); local _ = require("@ouro/src/VM/Internal/Direct")'
    inc_script.write_text(
        f"""
local t0 = os.clock(); local Ouro = require("@ouro"); local rootMs = (os.clock() - t0) * 1000
local t1 = os.clock(); {vm_init_stmt}; local vmMs = (os.clock() - t1) * 1000
local t2 = os.clock(); local _ = Ouro.parse("return 1"); local parseMs = (os.clock() - t2) * 1000
local t3 = os.clock(); local _ = Ouro.Compiler; local compMs = (os.clock() - t3) * 1000
local totalMs = (os.clock() - t0) * 1000
print(string.format("%.6f %.6f %.6f %.6f %.6f", rootMs, vmMs, parseMs, compMs, totalMs))
""".strip()
        + "\n",
        encoding="utf-8",
    )
    root_samples: list[float] = []
    vm_samples: list[float] = []
    parse_samples: list[float] = []
    comp_samples: list[float] = []
    total_samples: list[float] = []
    for _ in range(3):
        parts = [float(x) for x in _run_luau(inc_script, flags).strip().splitlines()[-1].split()]
        root_samples.append(parts[0])
        vm_samples.append(parts[1])
        parse_samples.append(parts[2])
        comp_samples.append(parts[3])
        total_samples.append(parts[4])
    for s in (root_samples, vm_samples, parse_samples, comp_samples, total_samples):
        s.sort()

    res: dict[str, Any] = {
        "ouro_root_ms": round(ouro_root, 3),
        "ouro_vm_require_ms": round(ouro_vm_req, 3),
        "ouro_vm_ms": round(vm_samples[1], 3),
        "ouro_parser_ms": round(parse_samples[1], 3),
        "ouro_compiler_ms": round(comp_samples[1], 3),
        "ouro_total_ms": round(total_samples[1], 3),
    }
    if has_compila:
        res["luaucompila_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@luaucompila")'), 3)
        res["luaucompila_vm_ms"] = round(
            _probe_cold_require(stage_dir, flags, 'local _ = require("@luaucompila/VM")'), 3
        )
    if has_compila_baked:
        res["luaucompila_baked_ms"] = round(
            _probe_cold_require(stage_dir, flags, 'local _ = require("@luaucompila_baked")'), 3
        )
    if has_finu:
        res["finu_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@finu")'), 3)
    if has_lc:
        res["luauception_full_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@lc/Full")'), 3)
        res["luauception_compiler_ms"] = round(
            _probe_cold_require(stage_dir, flags, 'local _ = require("@lc/Compiler")'), 3
        )
        res["luauception_vm_ms"] = round(_probe_cold_require(stage_dir, flags, 'local _ = require("@lc/VM")'), 3)
    return res


def _footprint(
    compila_src: Path | None = None,
    finu_path: Path | None = None,
    lc_dir: Path | None = None,
) -> dict[str, Any]:
    src_files = sorted((ROOT / "src").rglob("*.luau"))
    src_bytes = sum(p.stat().st_size for p in src_files)
    fp: dict[str, Any] = {
        "ouro": {
            "files": len(src_files),
            "bytes": src_bytes,
            "wally_limit_bytes": 2 * 1024 * 1024,
        }
    }
    if compila_src is not None and compila_src.is_dir():
        all_files = sorted(compila_src.rglob("*.luau"))
        baked_files = [p for p in all_files if "BakedVM" in p.relative_to(compila_src).parts]
        core_files = [p for p in all_files if "BakedVM" not in p.relative_to(compila_src).parts]
        fp["luaucompila_vm"] = {
            "files": len(core_files),
            "bytes": sum(p.stat().st_size for p in core_files),
        }
        fp["luaucompila_baked"] = {
            "files": len(all_files),
            "bytes": sum(p.stat().st_size for p in all_files),
            "baked_only_files": len(baked_files),
            "baked_only_bytes": sum(p.stat().st_size for p in baked_files),
        }
    if finu_path is not None and finu_path.is_file():
        fp["finu"] = {"files": 1, "bytes": finu_path.stat().st_size}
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
    compila_path: Path | None = None,
    finu_path: Path | None = None,
    lc_dir: Path | None = None,
) -> tuple[Path | None, Path | None, Path | None]:
    compila_src: Path | None = None
    if compila_path is not None:
        if not compila_path.exists():
            raise FileNotFoundError(f"LuauCompila path not found: {compila_path}")
        if (compila_path / "Source" / "init.luau").is_file():
            compila_src = compila_path / "Source"
        elif (compila_path / "init.luau").is_file():
            compila_src = compila_path
        else:
            raise FileNotFoundError(f"LuauCompila Source/init.luau not found under: {compila_path}")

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
    return compila_src, finu_file, lc_dir


@contextmanager
def _staged_workspace(
    compila_src: Path | None = None,
    finu_file: Path | None = None,
    lc_dir: Path | None = None,
    use_host_compile: bool = True,
) -> Iterator[tuple[Path, Path]]:
    with tempfile.TemporaryDirectory(prefix="ouro-bench-") as tmp:
        stage = Path(tmp)
        aliases: dict[str, str] = {"ouro": str(ROOT)}
        if compila_src is not None:
            aliases["luaucompila"] = str(compila_src)
            if (compila_src / "BakedVM" / "init.luau").is_file():
                aliases["luaucompila_baked"] = str(compila_src / "BakedVM")
        if finu_file is not None:
            aliases["finu"] = str(finu_file)
        if lc_dir is not None:
            aliases["lc"] = str(lc_dir)

        (stage / ".luaurc").write_text(json.dumps({"aliases": aliases}, indent=2), encoding="utf-8")
        shutil.copytree(WORKLOADS_DIR, stage / "workloads")
        staged_run = stage / "run.luau"
        shutil.copy2(RUN_LUAU, staged_run)
        _stage_bench_inputs(stage, use_host_compile=use_host_compile)
        yield stage, staged_run


def _check_competitors(
    payload: dict[str, Any],
    expect_compila: bool = False,
    expect_finu: bool = False,
    expect_lc: bool = False,
) -> None:
    comps = payload.get("competitors") or {}
    if expect_compila and not comps.get("luaucompila"):
        raise RuntimeError("LuauCompila was requested but failed to load in Luau")
    if expect_finu and not comps.get("finu"):
        raise RuntimeError("Finu was requested (--finu) but failed to load in Luau")
    if expect_lc and not comps.get("luauception"):
        raise RuntimeError("LuauCeption was requested (--luauception) but failed to load in Luau")


def _merge_timing_cells(cells: list[dict[str, Any]], total_rounds: int) -> dict[str, Any]:
    """Merge per-round timing cells, preserving failures, median p50Ms, and true minMs."""
    failed = [c for c in cells if c.get("status") != "ok"]
    ok_cells = [c for c in cells if c.get("status") == "ok" and "p50Ms" in c]
    if failed or len(cells) != total_rounds:
        first_fail = failed[0] if failed else {"status": "error", "error": "missing round cell"}
        return {
            "status": first_fail.get("status", "error"),
            "error": first_fail.get("error", "round failure"),
            "failedRounds": len(failed) + (total_rounds - len(cells)),
            "totalRounds": total_rounds,
        }
    if ok_cells:
        p50s = [float(c["p50Ms"]) for c in ok_cells]
        mins = [float(c.get("minMs", c["p50Ms"])) for c in ok_cells]
        merged = dict(ok_cells[0])
        merged["p50Ms"] = statistics.median(p50s)
        merged["minMs"] = min(mins)
        return merged
    return dict(cells[0])


def _aggregate_rounds(rounds: list[dict[str, Any]]) -> dict[str, Any]:
    """Combine multiple isolated benchmark rounds across all sections, retaining failures and true minMs."""
    if len(rounds) == 1:
        return rounds[0]
    base = json.loads(json.dumps(rounds[0]))
    total_rounds = len(rounds)
    for section in ("vm", "compile", "deserialize"):
        by_round_id = [
            {str(r["name"]): r for r in rnd.get(section, []) if isinstance(r, dict) and "name" in r}
            for rnd in rounds
        ]
        for row in base.get(section, []):
            wid = str(row["name"])
            all_keys: set[str] = set()
            for rmap in by_round_id:
                rrow = rmap.get(wid)
                if rrow:
                    for k, v in rrow.items():
                        if isinstance(v, dict) and "status" in v:
                            all_keys.add(k)
            for key in all_keys:
                cells = [
                    rmap[wid][key]
                    for rmap in by_round_id
                    if wid in rmap and isinstance(rmap[wid].get(key), dict) and "status" in rmap[wid][key]
                ]
                if cells:
                    row[key] = _merge_timing_cells(cells, total_rounds)
            if section == "compile":
                for scalar_key in ("lex_p50_ms", "parse_p50_ms", "compile_only_o2_p50_ms"):
                    vals = [
                        float(rmap[wid][scalar_key])
                        for rmap in by_round_id
                        if wid in rmap and isinstance(rmap[wid].get(scalar_key), (int, float))
                    ]
                    if vals:
                        row[scalar_key] = statistics.median(vals)
    for dict_section in ("cold_load_run", "sandbox_cold"):
        base_sec = base.get(dict_section)
        if not isinstance(base_sec, dict):
            continue
        all_keys_d: set[str] = set()
        for rnd in rounds:
            sec = rnd.get(dict_section)
            if isinstance(sec, dict):
                for k, v in sec.items():
                    if isinstance(v, dict) and "status" in v:
                        all_keys_d.add(k)
        for key in all_keys_d:
            cells = [
                rnd[dict_section][key]
                for rnd in rounds
                if isinstance(rnd.get(dict_section), dict)
                and isinstance(rnd[dict_section].get(key), dict)
                and "status" in rnd[dict_section][key]
            ]
            if cells:
                base_sec[key] = _merge_timing_cells(cells, total_rounds)
    return base


def _cell_p50(row: dict[str, Any], key: str) -> float | None:
    cell = row.get(key)
    if isinstance(cell, dict) and cell.get("status") == "ok" and "p50Ms" in cell:
        return float(cell["p50Ms"])
    return None


def format_comparison(baseline: dict[str, Any], current: dict[str, Any]) -> str:
    """Format a before-vs-after p50 delta report comparing Ouro timings across modes."""
    lines: list[str] = []
    for mode_key in ("interp", "codegen"):
        b_mode = baseline.get("modes", {}).get(mode_key)
        c_mode = current.get("modes", {}).get(mode_key)
        if not isinstance(b_mode, dict) or not isinstance(c_mode, dict):
            continue
        lines.append(f"=== {mode_key.upper()} DELTA (current vs baseline) ===")
        lines.append(
            f"{'workload':<26} | {'ouro before':>11} -> {'ouro after':>10} {'delta':>8} | "
            f"{'guard before':>12} -> {'guard after':>11} {'delta':>8}"
        )
        b_vm = {r["name"]: r for r in b_mode.get("vm", [])}
        for row in c_mode.get("vm", []):
            name = row["name"]
            brow = b_vm.get(name)
            if not brow:
                continue
            bo, co = _cell_p50(brow, "ouro"), _cell_p50(row, "ouro")
            bg, cg = _cell_p50(brow, "ouro_guarded"), _cell_p50(row, "ouro_guarded")
            if bo is not None and co is not None:
                do = (co - bo) / max(bo, 1e-9) * 100.0
                o_col = f"{bo:>8.3f} ms -> {co:>7.3f} ms {do:>+7.1f}%"
            else:
                o_col = f"{'DNF' if bo is None else f'{bo:.3f} ms':>11} -> {'DNF' if co is None else f'{co:.3f} ms':>10} {'n/a':>8}"
            if bg is not None and cg is not None:
                dg = (cg - bg) / max(bg, 1e-9) * 100.0
                g_col = f"{bg:>9.3f} ms -> {cg:>8.3f} ms {dg:>+7.1f}%"
            else:
                g_col = f"{'DNF' if bg is None else f'{bg:.3f} ms':>12} -> {'DNF' if cg is None else f'{cg:.3f} ms':>11} {'n/a':>8}"
            lines.append(f"{name:<26} | {o_col} | {g_col}")

        b_comp = {r["name"]: r for r in b_mode.get("compile", [])}
        comp_lines: list[str] = []
        for row in c_mode.get("compile", []):
            name = row["name"]
            brow = b_comp.get(name)
            if not brow:
                continue
            bo, co = _cell_p50(brow, "ouro"), _cell_p50(row, "ouro")
            if bo is not None and co is not None:
                do = (co - bo) / max(bo, 1e-9) * 100.0
                comp_lines.append(f"{name:<26} | {bo:>8.3f} ms -> {co:>7.3f} ms {do:>+7.1f}%")
            else:
                comp_lines.append(
                    f"{name:<26} | {'DNF' if bo is None else f'{bo:.3f} ms':>11} -> {'DNF' if co is None else f'{co:.3f} ms':>10} {'n/a':>8}"
                )
        if comp_lines:
            lines.append("-- O2 compilation --")
            lines.extend(comp_lines)
        lines.append("")
    return "\n".join(lines).rstrip()


def verify_suite(
    compila_path: Path | None = None,
    finu_path: Path | None = None,
    lc_dir: Path | None = None,
    quick: bool = False,
    no_baked: bool = False,
) -> None:
    compila_src, finu_file, lc_resolved = _resolve_inputs(compila_path, finu_path, lc_dir)
    extra = ["--verify", "--json"]
    if quick:
        extra.append("--quick")
    if no_baked:
        extra.append("--no-baked")
    with _staged_workspace(compila_src, finu_file, lc_resolved) as (_stage, staged_run):
        for mode_key, flags in MODE_SEQUENCE:
            print(f"[verify] checking {mode_key} ({' '.join(flags)})...")
            raw = _run_luau(staged_run, flags, extra)
            payload = json.loads(raw.strip().splitlines()[-1])
            if payload.get("status") != "ok":
                raise RuntimeError(f"verification failed for {mode_key}: {payload}")
            _check_competitors(
                payload,
                expect_compila=compila_src is not None,
                expect_finu=finu_file is not None,
                expect_lc=lc_resolved is not None,
            )
            print(f"[verify] {mode_key} ok: {json.dumps(payload['checked'])}")


def check_anti_game_payload(
    payload: dict[str, Any],
    threshold: float = 2.5,
    norm_threshold: float = 2.0,
    expected_min_pairs: int = 18,
) -> None:
    """Validate an `--anti-game` JSON payload across both Direct and Guarded tiers."""
    if payload.get("status") != "ok":
        raise RuntimeError(f"anti-game perturbation cliff check failed: {payload}")
    expected_count = max(expected_min_pairs, int(payload.get("expectedCount") or 0))
    for field, tier_label in (("pairs", "direct"), ("guardedPairs", "guarded")):
        rows = payload.get(field)
        if not isinstance(rows, list) or len(rows) < expected_count:
            raise RuntimeError(
                f"anti-game {tier_label} coverage incomplete: got {0 if not isinstance(rows, list) else len(rows)}, expected >= {expected_count}"
            )
        seen_ids: set[str] = set()
        for row in rows:
            rid = str(row.get("id", ""))
            if not rid or rid in seen_ids:
                raise RuntimeError(f"anti-game {tier_label} duplicate or missing pair id: {row}")
            seen_ids.add(rid)
            ratio = float(row["ratio"])
            if not math.isfinite(ratio) or ratio > threshold:
                raise RuntimeError(
                    f"anti-game {tier_label} cliff violation on {rid}: ratio {ratio:.2f}x > {threshold:.1f}x"
                )
            if "normRatio" in row:
                nratio = float(row["normRatio"])
                if not math.isfinite(nratio) or nratio > norm_threshold:
                    raise RuntimeError(
                        f"anti-game {tier_label} host-normalized cliff violation on {rid}: "
                        f"normRatio {nratio:.2f}x > {norm_threshold:.1f}x"
                    )


def _aggregate_anti_game_rounds(
    round_payloads: list[dict[str, Any]],
    threshold: float = 2.5,
    norm_threshold: float = 2.0,
) -> dict[str, Any]:
    """Combine multiple isolated `--anti-game` process rounds via per-pair median."""
    if len(round_payloads) == 1:
        return round_payloads[0]
    base = json.loads(json.dumps(round_payloads[0]))
    failures: list[dict[str, Any]] = []
    for field, tier_label, max_key, worst_key, nmax_key, nworst_key in (
        ("pairs", "direct", "maxRatio", "worstId", "maxNormRatio", "worstNormId"),
        ("guardedPairs", "guarded", "guardedMaxRatio", "guardedWorstId", "guardedMaxNormRatio", "guardedWorstNormId"),
    ):
        by_round = [{str(r["id"]): r for r in p.get(field, []) if isinstance(r, dict) and "id" in r} for p in round_payloads]
        max_r, worst_id = 1.0, ""
        max_nr, worst_nid = 1.0, ""
        for row in base.get(field, []):
            rid = str(row["id"])
            samples = [rm[rid] for rm in by_round if rid in rm]
            for metric in ("baseMs", "perturbedMs", "hostBaseMs", "hostPerturbedMs", "hostRatio", "ratio", "normRatio"):
                vals = [float(s[metric]) for s in samples if metric in s]
                if vals:
                    row[metric] = statistics.median(vals)
            r_val = float(row["ratio"])
            nr_val = float(row.get("normRatio", 1.0))
            if r_val > max_r:
                max_r, worst_id = r_val, rid
            if nr_val > max_nr:
                max_nr, worst_nid = nr_val, rid
            passed = r_val <= threshold and nr_val <= norm_threshold
            row["passed"] = passed
            if not passed:
                failures.append({"id": rid, "tier": tier_label, "ratio": r_val, "normRatio": nr_val})
        base[max_key], base[worst_key] = max_r, worst_id
        base[nmax_key], base[nworst_key] = max_nr, worst_nid
    base["failures"] = failures
    base["rounds"] = len(round_payloads)
    base["status"] = "ok" if not failures else "failed"
    return base


def run_anti_game(rounds: int = 3) -> dict[str, Any]:
    out: dict[str, Any] = {}
    n_rounds = max(1, rounds)
    with _staged_workspace() as (_stage, staged_run):
        for mode_key, flags in MODE_SEQUENCE:
            print(
                f"[anti-game] auditing 18 perturbation pairs (direct + guarded, {n_rounds} round(s)) "
                f"in {mode_key} ({' '.join(flags)})..."
            )
            round_payloads: list[dict[str, Any]] = []
            for _ in range(n_rounds):
                raw = _run_luau(staged_run, flags, ["--anti-game", "--json"])
                round_payloads.append(json.loads(raw.strip().splitlines()[-1]))
            payload = _aggregate_anti_game_rounds(round_payloads)
            check_anti_game_payload(payload)
            out[mode_key] = payload
            print(
                f"[anti-game] {mode_key} ok: {payload['count']} pairs ({n_rounds} round median): "
                f"direct raw {payload['maxRatio']:.2f}x ({payload['worstId']}) / "
                f"norm {payload.get('maxNormRatio', 1.0):.2f}x ({payload.get('worstNormId', '')}), "
                f"guarded raw {payload['guardedMaxRatio']:.2f}x ({payload['guardedWorstId']}) / "
                f"norm {payload.get('guardedMaxNormRatio', 1.0):.2f}x ({payload.get('guardedWorstNormId', '')}), "
                f"caps {payload['threshold']:.1f}x / {payload.get('normThreshold', 2.0):.1f}x"
            )
    return out


def run_suite(
    compila_path: Path | None = None,
    finu_path: Path | None = None,
    lc_dir: Path | None = None,
    compila_ref: str = PINNED_LUAUCOMPILA_SHA[:7],
    finu_ref: str = PINNED_FIN_SHA[:7],
    lc_version: str = PINNED_LC_VERSION,
    rounds: int = 3,
    quick: bool = False,
    no_baked: bool = False,
) -> dict[str, Any]:
    compila_src, finu_file, lc_resolved = _resolve_inputs(compila_path, finu_path, lc_dir)
    extra = ["--json"]
    if quick:
        extra.append("--quick")
    if no_baked:
        extra.append("--no-baked")

    has_baked = compila_src is not None and (compila_src / "BakedVM" / "init.luau").is_file() and not no_baked

    with _staged_workspace(compila_src, finu_file, lc_resolved) as (stage, staged_run):
        modes: dict[str, Any] = {}
        for mode_key, flags in MODE_SEQUENCE:
            print(f"[bench] measuring {mode_key} ({' '.join(flags)}, {rounds} round(s))...")
            cold = _measure_cold_requires(
                stage,
                flags,
                has_compila=compila_src is not None,
                has_compila_baked=has_baked,
                has_finu=finu_file is not None,
                has_lc=lc_resolved is not None,
            )
            round_results: list[dict[str, Any]] = []
            for r in range(max(1, rounds)):
                if rounds > 1:
                    print(f"[bench]   {mode_key} round {r + 1}/{rounds}...")
                raw = _run_luau(staged_run, flags, extra)
                suite_data = json.loads(raw.strip().splitlines()[-1])
                _check_competitors(
                    suite_data,
                    expect_compila=compila_src is not None,
                    expect_finu=finu_file is not None,
                    expect_lc=lc_resolved is not None,
                )
                round_results.append(suite_data)
            merged = _aggregate_rounds(round_results)
            merged["cold_require"] = cold
            modes[mode_key] = merged

    return {
        "meta": {
            "generated_at": datetime.now(timezone.utc).isoformat(),
            "luau_version": _luau_version(),
            "ouro_version": _ouro_version(),
            "luaucompila_ref": compila_ref,
            "finu_ref": finu_ref,
            "luauception_version": lc_version,
            "rounds": rounds,
            "interleaved": True,
            "quick": quick,
            "cpu": _read_cpu_model(),
            "os": f"{platform.system()} {platform.machine()}",
            "instruction_limit_guarded": 50_000_000,
            "shared_bytecode_compiler": "luau-compile 0.750 -O2 -g1 --fflags=false"
            if shutil.which("luau-compile")
            else "Ouro O2",
            "footprint": _footprint(compila_src, finu_file, lc_resolved),
        },
        "modes": modes,
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--luaucompila", type=Path, help="Path to LuauCompila repo root or Source directory")
    ap.add_argument("--finu", type=Path, help="Path to Finu Source.luau, Finu directory, or Fin repo root")
    ap.add_argument(
        "--luauception",
        type=Path,
        help="Path to extracted LuauCeption directory (Full.luau, Compiler.luau, VM.luau)",
    )
    ap.add_argument(
        "--fetch-deps",
        nargs="?",
        const=DEFAULT_DEPS_CACHE,
        type=Path,
        help=f"Download and cache pinned LuauCompila, Finu, and LuauCeption sources (default: {DEFAULT_DEPS_CACHE})",
    )
    ap.add_argument("--compila-ref", default=PINNED_LUAUCOMPILA_SHA[:7], help="Pinned LuauCompila ref label")
    ap.add_argument("--finu-ref", default=PINNED_FIN_SHA[:7], help="Pinned Fin commit/ref label for metadata")
    ap.add_argument("--lc-version", default=PINNED_LC_VERSION, help="Pinned LuauCeption version for metadata")
    ap.add_argument("--verify", action="store_true", help="Verify parity and correctness without running timings")
    ap.add_argument(
        "--anti-game",
        action="store_true",
        help="Run 18 semantic perturbation pairs and enforce <=2.5x raw and <=2.0x host-normalized cliff caps",
    )
    ap.add_argument(
        "--rounds",
        type=int,
        default=None,
        help="Number of isolated process rounds to aggregate via median (default: 3 for full runs, 1 for --quick)",
    )
    ap.add_argument("--quick", action="store_true", help="Run fast 2-per-category smoke subset")
    ap.add_argument(
        "--no-baked",
        action="store_true",
        help="Skip LuauCompila BakedVM (152 total files / 10.20 MiB; 131 baked-only / 9.65 MiB)",
    )
    ap.add_argument(
        "--require-luau-compile",
        action="store_true",
        help="Fail if the upstream luau-compile binary is missing from PATH (prevents silent fallback)",
    )
    ap.add_argument("--compare", type=Path, help="Compare output against a baseline results.json file")
    ap.add_argument(
        "--compare-only",
        action="store_true",
        help="Only print comparison between --compare and --out without running benchmarks",
    )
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

    if args.require_luau_compile and shutil.which("luau-compile") is None:
        raise SystemExit("--require-luau-compile was specified, but `luau-compile` is not on PATH")

    compila_path, finu_path, lc_path = args.luaucompila, args.finu, args.luauception
    if args.fetch_deps is not None:
        fetched_compila, fetched_finu, fetched_lc = fetch_pinned_deps(args.fetch_deps)
        compila_path = compila_path or fetched_compila
        finu_path = finu_path or fetched_finu
        lc_path = lc_path or fetched_lc

    rounds = max(1, args.rounds) if args.rounds is not None else (1 if args.quick else 3)

    if args.anti_game:
        run_anti_game(rounds=rounds)
        if not args.verify:
            return

    if args.verify:
        verify_suite(compila_path, finu_path, lc_path, quick=args.quick, no_baked=args.no_baked)
        return

    results = run_suite(
        compila_path,
        finu_path,
        lc_path,
        compila_ref=args.compila_ref,
        finu_ref=args.finu_ref,
        lc_version=args.lc_version,
        rounds=rounds,
        quick=args.quick,
        no_baked=args.no_baked,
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
