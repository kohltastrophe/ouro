---
title: Choosing an Entrypoint
description: Pick the right Ouro API for your workload and compare trade-offs against Roblox loadstring, LuauCompila, Finu, Fiu, and LuauCeption.
outline: deep
sidebar_position: 5
---

# Choosing an Entrypoint

Pick the narrowest Ouro entrypoint that matches your trust boundary and performance goal.

## Decision Guide Inside Ouro

| Need | Use | Notes |
| :--- | :--- | :--- |
| Run one untrusted script safely | [`Ouro.run`](/api/Ouro#run) | Defaults to `"balanced"` preset, `mode = "text"` for strings, returns `(ok, ...resultsOrErr)`. |
| Evaluate a single Luau expression safely | [`Ouro.eval`](/api/Ouro#eval) | Wraps source text as `return <expression>` under `"balanced"` preset by default; returns `(ok, ...resultsOrErr)`. |
| Run many scripts under a shared policy | [`Ouro.sandbox`](/api/Ouro#sandbox-1) | Define globals, libraries, and budgets once; call `:fork()` per user, `:resetBudgets()` between ticks, or `:reset()` to also clear guest globals and RNG. |
| Maximum warm VM speed on trusted code | [`Ouro.load`](/api/Ouro#load) / [`VM.loadBytecode`](/api/VM#loadbytecode) | Runs on the Tier-1 direct host-frame VM without preset limits; isolated env by default. |
| Skip parser & compiler completely at runtime | [`VM.loadBytecode`](/api/VM#loadbytecode) / [`VM.loadProto`](/api/VM#loadproto) | Only loads `Ouro.VM`; works well for server-compiled scripts and plugin bytecode. |
| Compile source or AST for storage or inspection | [`Ouro.compile`](/api/Ouro#compile) / [`Ouro.compileResult`](/api/Ouro#compileresult-1) | `compile` returns `(bytecode?, err?)`; `compileResult` returns structured diagnostics and `BytecodeBuilder`. |
| Parse, lint, print, or rewrite source | [`Ouro.parse`](/api/Ouro#parse) | Flat numeric arena; `:text()`, `:formatDiagnostics()`, `lossless = true` + `:reconstruct()`, `:print()` / [`Ast.print`](/api/Ast#print). |
| Verify or inspect bytecode without running it | [`Ouro.Bytecode`](/api/Bytecode) | `verify`, `deserialize`, `serialize`, `disassemble` all return uniform `(value?, err?)` tuples. |

## Ouro vs Alternatives

Each runtime makes a different engineering trade-off:

| Tool | Runs on Roblox Client? | Built-in Compiler? | Sandbox Limits (`insn` / `timeout` / `memory` / `pattern`)? | Warm Execution Speed |
| :--- | :--- | :--- | :--- | :--- |
| **Roblox `loadstring`** | Server only (disabled by default; requires `ServerScriptService.LoadStringEnabled`) | Native C++ Luau | None (runs directly in engine; infinite loops or memory bombs hit script timeout / server OOM) | Native C++ engine (fastest) |
| **Ouro** | Server and client (pure Luau) | Full Luau `0.750` `O0`–`O2` + lossless AST + printer + verifier | Built-in presets (`strict` / `balanced` / `trusted`), per-env `PCG32` RNG, non-swallowable budgets, step-budgeted patterns | 3-tier `@native` VM (Tier-1 direct host-frame + Tier-2 guarded threaded + Tier-3 debug) |
| **LuauCompila** | Server and client (pure Luau, MIT) | Full Luau `0.750` `O0`–`O2` (no verifier or lossless AST) | Custom environment table only | Direct VM (`VM`) or `10.20 MiB` pre-baked register-variant VM (`BakedVM`, exceeds Wally's `2 MiB` cap) |
| **Finu** | Server and client (pure Luau, AGPL-3.0) | No (requires external Luau `v9` bytecode compiler) | Custom environment table only | `@native` closure-threaded translator |
| **Fiu** | Server and client (pure Luau) | No (requires external bytecode compiler) | Manual hook/env wiring | Pure-Luau interpreter |
| **LuauCeption** | Server and client (WASM compiled to Luau) | Embedded C++ Luau `0.654` via WASM | Manual C API wiring (`lua_State`); `pcall` unwinding throws in WASM C++ exceptions | Emscripten WASM VM in Luau |

### When Not to Use Ouro

- **Trusted server-only code where native speed is required:** If you control the code and don't need sandboxing, deploy normal Luau `ModuleScript`s instead of an embedded VM.
- **Full static type checking:** Ouro parses all Luau `0.750` type annotations and `.d.luau` declarations, and emits compiler `typeinfo`, but does not include Luau's type checker (`Luau.Analysis`).
- **Experimental `v100` class execution:** Ouro parses, compiles, and decodes experimental class syntax/bytecode (`v100`), while the VM rejects `v100` execution until upstream stabilizes class runtime semantics.
