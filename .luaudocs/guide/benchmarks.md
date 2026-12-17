---
title: Benchmarks
description: Comparing Ouro against LuauCompila, Finu, and LuauCeption across 186 VM workloads, O2 compilation, cold startup, and package size.
outline: deep
sidebar_position: 4
---

# Benchmarks

The `benchmark` job in [`.github/workflows/ci.yml`](https://github.com/kohltastrophe/ouro/blob/main/.github/workflows/ci.yml) runs sequentially on Ubuntu runners under headless `luau 0.750`, leading with **Interpreter (`-O2`)** execution (matching standard non-codegen Roblox clients and servers) and then **Native Codegen (`--codegen -O2`)**. Before timing any workload, [`docs/benchmarks/bench.py`](https://github.com/kohltastrophe/ouro/blob/main/docs/benchmarks/bench.py) runs `--verify` for exact output parity against host Luau `0.750` and `--anti-game` to verify zero benchmark-stencil performance cliffs.

## Results

<Tabs>
<TabItem value="interp" label="Interpreter (-O2)" default>

[![Ouro vs LuauCompila vs Finu vs LuauCeption interpreter benchmark](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart-interp.svg)](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart-interp.svg)

</TabItem>
<TabItem value="codegen" label="Native Codegen (--codegen -O2)">

[![Ouro vs LuauCompila vs Finu vs LuauCeption native codegen benchmark](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart.svg)](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart.svg)

</TabItem>
</Tabs>

Raw timing, cold-require, and code-footprint metrics are published alongside the SVG charts in [`results.json`](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/results.json) on the `assets` branch.

### Snapshot (3-round interleaved median, Luau `0.750`)

| Engine | Interpreter (`-O2`, x host) | Codegen (`--codegen -O2`, x host) | Completed (`186`) | O2 Compile (`8` corpora, parity) | Source Size |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Ouro (Direct)** | **`5.90×`** | **`4.80×`** | `186 / 186` | **`116.9 ms`** (`-O2`) / **`59.4 ms`** (`--codegen`), **`8/8` byte-exact** | `1.75 MiB` (`420 KiB` Wally zip) |
| **LuauCompila BakedVM** | `6.37×` | `5.68×` | `186 / 186` | `131.0 ms` (`-O2`) / `71.6 ms` (`--codegen`), `5/8` byte-exact | `10.20 MiB` (`152` files, `> 5×` Wally cap) |
| **LuauCompila VM** | `8.04×` | `6.97×` | `186 / 186` | Same compiler as above | `563 KiB` (`21` files) |
| **Finu** | `12.40×` | `10.33×` | `186 / 186` | No compiler | `150 KiB` (`1` file, AGPL-3.0) |
| **Ouro (Guarded, `50M` insn + limits)** | `21.45×` | `15.77×` | `186 / 186` | Same compiler as Ouro | Same package |
| **LuauCeption (`0.654` WASM)** | `360.02×` | `362.61×` | `174 / 186` (`12` DNF) | `1,204.9 ms` (`-O2`, `7/8`) / `1,220.9 ms` (`--codegen`, `7/8`) | `5.41 MiB` (`Full.luau`) |

Ouro finishes first overall in both execution modes and in `O2` compilation, sweeping all `9` of `9` workload categories in Interpreter (`-O2`) and Native Codegen (`--codegen -O2`).

In Interpreter (`-O2`, no codegen), Ouro runs at `5.90×` host. That is `1.08×` faster than the `10.20 MiB` pre-baked LuauCompila BakedVM (`118/186` wins), `1.36×` faster than standard LuauCompila VM (`184/186` wins), `2.10×` faster than Finu (`186/186` wins), and `61.0×` faster than LuauCeption.

Under Native Codegen (`--codegen -O2`), Ouro runs at `4.80×` host. That is `1.18×` faster than BakedVM (`159/186` wins), `1.45×` faster than LuauCompila VM (`184/186` wins), `2.15×` faster than Finu (`186/186` wins), and `75.5×` faster than LuauCeption.

Across all `8` compiler corpora, Ouro wins `8/8` on both p50 and min in both modes: `1.12×` faster than LuauCompila in `-O2` (`116.9 ms` vs `131.0 ms`) and `1.21×` faster in `--codegen -O2` (`59.4 ms` vs `71.6 ms`). It also matches `luau-compile 0.750 --fflags=false` byte-for-byte on all `8/8` corpora (vs `5/8` for LuauCompila). On `cold-load-run` (fresh environment + 1k loop), Ouro finishes in `0.0253 ms` under `--codegen -O2` (beating BakedVM `0.0270 ms`, LuauCompila VM `0.0380 ms`, and Finu `0.0442 ms`) and `0.0609 ms` under `-O2` (beating LuauCompila VM `0.0673 ms` and Finu `0.0852 ms`, within `1.8 us` of BakedVM `0.0591 ms`).

## Capabilities & Footprint

| Capability | Ouro | LuauCompila (`VM` / `BakedVM`) | Finu ([Fin](https://github.com/SovereignSatellite/Fin)) | LuauCeption (`0.654`) |
| :--- | :--- | :--- | :--- | :--- |
| **Lexer & lossless AST** | Yes (`reconstruct()`, `Ouro.Ast.print()`, `:formatDiagnostics()`) | Compiler AST only | No | C++/WASM only |
| **Luau `0.750` bytecode compiler (`O0`–`O2`)** | Yes (pure Luau, oracle-verified) | Yes (pure Luau) | No | Luau `0.654` via WASM |
| **Bytecode disassembler & verifier** | Yes (`v3`–`v14` verified, uniform `(val?, err?)`) | No verifier | Deserializes `v9` only | C++/WASM only |
| **Sandboxed register VM** | 3-tier VM: Tier-1 direct host-frame VM + Tier-2 guarded threaded VM + Tier-3 debug dispatch | `VM`: standard direct VM; `BakedVM`: 131 pre-baked register-coordinate variant modules (152 total files) | `@native` closure-threaded translator | WASM C VM (`lua_State`) |
| **Safe-by-default presets & budgets** | Built-in (`Ouro.run`, `Ouro.sandbox`, `PRESETS`, `ResourceLimits`) | Custom env table only | Custom env table only | Custom C setup |
| **Per-environment RNG & isolation** | Built-in (`0.750` `PCG32`, cross-sandbox `debug`/`getfenv` isolation) | Manual env table | Manual env table | Manual metatable env |
| **Wally `< 2 MiB` package fit** | Yes (`< 1 MiB` zip) | `VM` fits (`563 KiB`); `BakedVM` is **`10.20 MiB`** (`152` total files; `131` baked-only = `9.65 MiB`, `> 5.1×` Wally cap) | Yes (`150 KiB`) | No (`5.4 MiB` WASM blob) |
| **License** | MIT | MIT | AGPL-3.0 | MIT |

## What's Measured

Every run exercises four stages defined in [`docs/benchmarks/run.luau`](https://github.com/kohltastrophe/ouro/blob/main/docs/benchmarks/run.luau) and [`docs/benchmarks/workloads/`](https://github.com/kohltastrophe/ouro/blob/main/docs/benchmarks/workloads):

- **Warm VM execution (`186` workloads across `9` categories):** Calls (`22`), Tables (`22`), Loops (`22`), Strings & Buffers (`20`), Arithmetic (`22`), Closures (`20`, every closure genuinely called or escaped), Metatables (`20`), Coroutines & Protected Calls (`18`), and Real-World Algorithms (`20`). Full charts roll up each category by geometric mean so all `9` domains stay readable.
- **Anti-gaming perturbation audit (`18` semantic pairs × Direct + Guarded):** `--anti-game` times `18` benign syntactic and structural perturbation pairs (operand commutation, loop direction, local vs inline constants, 3-field vs 5-field records, `ipairs` vs generalized `for`, `if`-expression vs `if`-statement, direct vs method calls, `for` vs `while`, 1 vs 2 captured upvalues, etc.) on both Ouro Direct and Ouro Guarded (`instructionLimit = 50M`) across `-O2` and `--codegen -O2` (`72` checks total, 3-round medians), failing if any pair exceeds a `2.5×` raw cliff or a `2.0×` excess host-normalized cliff.
- **O2 compilation (`8` corpora):** Full source-to-`O2` bytecode timing across `4` real Ouro source modules (`src/Internal/Lexer.luau`, `src/Internal/Parser.luau`, `src/VM/Internal/DirectBlocks.luau`, `src/Internal/Compiler.luau`) and `4` synthetic stress corpora (`tiny-120B`, `runtime-10KiB`, `runtime-50KiB`, `types-50KiB`), recording byte-for-byte parity against upstream `luau-compile 0.750 --fflags=false`, plus Ouro bytecode `deserialize` and `loadBytecode` latency.
- **Cold startup (`cold-load-run`, `cold-require (root)`, `cold-require (vm)`):** Fresh environment load + `1k` loop, plus paired subprocess `require` latency comparing Ouro's lazy root shell and eager VM module require (`Ouro.VM`, `Verifier`, `Direct`, `DirectBlocks`) against competitor modules (with separate incremental first-load timings recorded in `results.json`).

## Methodology

- **Shared `0.750` bytecode:** `bench.py` pre-compiles all VM workloads once with upstream `luau-compile --binary -O2 -g1 --fflags=false` so Ouro, LuauCompila (`VM` and `BakedVM`), and Finu execute identical bytecode (`Finu` receives the same bytecode lowered to `v9` with `CALLFB`, `FASTPCALL`, and post-v9 `FASTCALL*` instructions lowered to `CALL`/`NOP`).
- **Interpreter (`-O2`) first:** Because Roblox runs standard Luau bytecode without native codegen across many client platforms and unannotated scripts, `-O2` interpreter mode is the primary benchmark view, with `--codegen -O2` reported alongside it.
- **Rotating interleaved multi-round timing:** Every full run executes `3` isolated subprocess rounds (`--rounds 3`, median-aggregated) and rotates engine execution order per trial so thermal drift or GC phasing cannot favor any participant.
- **Fair sandbox configuration:** Ouro executes in its default isolated environment (`VM.createEnvironment()`), with `Ouro (guarded)` enforcing `instructionLimit = 50_000_000` (Tier 2). `LuauCeption` runs inside `luaL_sandbox(L)` on all non-global workloads; workloads that error under `0.654` WASM (such as `pcall` unwinding or `0.750` library additions) are recorded as `DNF` and excluded from its geometric mean instead of being penalized with an arbitrary timeout.
- **Per-row normalization & piecewise scale:** Geometric means normalize each row to its fastest completed entry (`1.0×`). Charts use a piecewise x-axis (expanded `0–3×` competitive zone across `70%` of plot width, compressed `3–10×+` tail) with stable WCAG-AA per-participant colors across both execution modes.

## Reproducing

Run parity verification, the anti-gaming perturbation audit, or a quick standalone run locally:

```sh
python3 docs/benchmarks/bench.py --verify --quick
python3 docs/benchmarks/bench.py --anti-game
luau -O2 docs/benchmarks/run.luau
```

Or fetch the pinned [LuauCompila](https://github.com/vantoanvh/LuauCompila), [Fin](https://github.com/SovereignSatellite/Fin) (`Finu`), and [LuauCeption](https://github.com/RadiatedExodus/LuauCeption) sources automatically and run the full sequential suite:

```sh
python3 docs/benchmarks/bench.py --fetch-deps --verify
python3 docs/benchmarks/bench.py --fetch-deps --anti-game
python3 docs/benchmarks/bench.py --fetch-deps
python3 docs/benchmarks/chart.py
```
