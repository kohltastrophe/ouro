---
title: Benchmarks
description: Comparing Ouro against Finu, Fiu, and LuauCeption across VM execution, O2 compilation, cold startup, and code size.
outline: deep
sidebar_position: 4
---

# Benchmarks

The `benchmark` job in [`.github/workflows/ci.yml`](https://github.com/kohltastrophe/ouro/blob/main/.github/workflows/ci.yml) runs sequentially on Ubuntu runners under headless `luau 0.749` across both `--codegen -O2` (matching Roblox native codegen) and `-O2` interpreter execution. Before timing any workload, [`docs/benchmarks/bench.py`](https://github.com/kohltastrophe/ouro/blob/main/docs/benchmarks/bench.py) runs `--verify` to confirm exact output parity against host Luau `loadstring`.

## Results

<Tabs>
<TabItem value="codegen" label="Native Codegen (--codegen -O2)" default>

[![Ouro vs Finu vs Fiu vs LuauCeption native codegen benchmark](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart.svg)](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart.svg)

</TabItem>
<TabItem value="interp" label="Interpreter (-O2)">

[![Ouro vs Finu vs Fiu vs LuauCeption interpreter benchmark](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart-interp.svg)](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart-interp.svg)

</TabItem>
</Tabs>

Raw timing, cold-require, and code-footprint metrics are published alongside the SVG charts in [`results.json`](https://raw.githubusercontent.com/kohltastrophe/ouro/assets/results.json) on the `assets` branch.

## Capabilities

| Capability | Ouro | Finu ([Fin](https://github.com/SovereignSatellite/Fin)) | Fiu | LuauCeption (`0.654`) |
| :--- | :--- | :--- | :--- | :--- |
| **Lexer & lossless AST** | Yes (`reconstruct()`, `:text()`, `:formatDiagnostics()`) | No | No | C++/WASM only |
| **Luau `0.749` bytecode compiler (`O0`–`O2`)** | Yes (pure Luau) | No | No | Luau `0.654` via WASM |
| **Bytecode disassembler & verifier** | Yes (`v3`–`v14` verified, uniform `(val?, err?)`) | Deserializes `v9` only | Deserializes only | C++/WASM only |
| **Sandboxed register VM** | `@native` block-threaded closure VM + host-loop compiler (lazy debug bytecode fallback) | `@native` closure-threaded translator | Interpreter loop | WASM C VM (`lua_State`) |
| **Safe-by-default presets & budgets** | Built-in (`Ouro.run`, `Ouro.sandbox`, `PRESETS`, `ResourceLimits`) | Custom env table only | Custom hooks only | Custom C setup |
| **Per-environment RNG & `getGlobal`/`setGlobal`** | Built-in (`PCG32`, cross-sandbox `debug`/`getfenv` isolation) | Manual env table | Manual metatable env | Manual metatable env |
| **Runtime architecture** | Pure `--!strict` Luau (MIT) | Pure `--!strict` Luau (AGPL-3.0) | Pure Luau (MIT) | Emscripten WASM in Luau |

## What's Measured

Every run exercises four stages defined in [`docs/benchmarks/run.luau`](https://github.com/kohltastrophe/ouro/blob/main/docs/benchmarks/run.luau):

- **Warm VM execution (`13` workloads):** Mixed loops and coroutines (`vm-suite`), `100k` arithmetic (`arith-100k`), recursive `fib(24)` (`fib-24`), `20k` upvalue closures (`closures-20k`), `5k` metatable method calls (`tables-meta-5k`), `20k` math fastcalls (`imports-20k`), `20k` global reads and writes (`globals-20k`), `2k` throwing `pcall` frames (`pcall-2k`), `20k` `ipairs` scans (`forin-gen-20k`), `2,000`-element quicksort (`quicksort-2k`), `10k` string formatting (`string-ops-10k`), `10k` `select` vararg calls (`varargs-10k`), and `20k` dictionary field updates (`table-dict-20k`).
- **O2 compilation (`5` corpora):** Full source-to-`O2` bytecode timing across `tiny-120B`, `runtime-10KiB`, `runtime-50KiB`, `runtime-250KiB`, and `types-50KiB` (measuring Ouro's lexer, parser, compiler, and full compile against LuauCeption's WASM compiler), plus Ouro bytecode `deserialize` and `loadBytecode` latency across `10–250 KiB`.
- **Cold load + run (`cold-load-run`):** Fresh environment or VM state per invocation followed by a `1k` arithmetic loop.
- **Cold `require` (`cold-require (root)` & `cold-require (vm)`):** Subprocess `require` latency comparing both Ouro's lazy root shell and eager VM load against competitor modules (`Finu/Source.luau`, `Fiu/Source.lua`, and `LuauCeption/Full.luau`), plus Ouro's incremental lazy loads (`Parser`, `Compiler`).

## Methodology

- **Sampling:** Warmed median (`p50`) over `7` runs (`5` for `fib-24` and `runtime-250KiB`; `9` for `cold-load-run`; `3` subprocess samples for `cold-require`). Treat gaps under roughly `10%` as run-to-run microbenchmark variance.
- **Fair sandbox configuration:** Ouro executes in its default isolated environment (`VM.createEnvironment()`), with `Ouro (guarded)` enforcing `instructionLimit = 50_000_000`. `Finu` runs `Finu.translate(Finu.deserialize(buf), makeStdEnv())` on `v9` bytecode lowered from Ouro's `O2` output (`CALLFB` and `FASTPCALL` rewritten to `CALL` + `NOP` and `NOP`, which `Finu` elides at translation time). `Fiu (fast)` configures `errorHandling = false`, `reuseClosures = true`, `vectorCtor = vector.create`, and static `useImportConstants = true` on all non-global workloads. `LuauCeption` runs inside `luaL_sandbox(L)` on all non-global workloads.
- **Handling `pcall-2k`:** LuauCeption throws `Infinity` in WASM C++ exception handling when guest errors unwind inside `pcall` (`pcall-2k`). Its bar renders as `DNF (error)` on the full charts, and its VM geometric mean averages the `12` completed workloads without adding an arbitrary timeout penalty.
- **Per-row normalization & piecewise scale:** Geometric means normalize each row to its fastest completed entry (`1.0×`). Charts use a piecewise x-axis (expanded `0–3×` competitive zone across `70%` of plot width, compressed `3–10×+` tail) with stable per-participant colors across both execution modes. Bars exceeding `10×` fade out cleanly and print the true multiple.

## Reproducing

Run parity verification or the self-contained Ouro suite locally without third-party dependencies:

```sh
python3 docs/benchmarks/bench.py --verify
luau --codegen -O2 docs/benchmarks/run.luau
```

Or fetch the pinned [Fin](https://github.com/SovereignSatellite/Fin) (`Finu`), [Fiu](https://github.com/rce-incorporated/Fiu), and [LuauCeption](https://github.com/RadiatedExodus/LuauCeption) sources automatically and run the sequential 4-way suite (pass `--compare baseline.json` to print before/after deltas):

```sh
python3 docs/benchmarks/bench.py --fetch-deps --verify
python3 docs/benchmarks/bench.py --fetch-deps
python3 docs/benchmarks/bench.py --fetch-deps --compare /path/to/baseline.json
python3 docs/benchmarks/chart.py
```
