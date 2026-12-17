<div align="right">
<a href="https://ouro.kohl.gg"><img align="left" src="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.luaudocs/public/logo.svg" width="128" alt="Ouro"></a>
<a href="https://ouro.kohl.gg"><picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-docs-dark.svg"><img alt="Docs" src="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-docs.svg"></picture></a>
<a href="https://ouro.kohl.gg/guide/benchmarks"><picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-benchmarks-dark.svg"><img alt="Benchmarks" src="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-benchmarks.svg"></picture></a>
<a href="https://github.com/kohltastrophe/ouro/releases"><picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-download-dark.svg"><img alt="Download" src="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-download.svg"></picture></a>
<a href="https://discord.gg/kohl"><picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-discord-dark.svg"><img alt="Discord" src="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/main/.github/img/link-discord.svg"></picture></a>
</div>
<br/>
<br/>
<br/>
<br/>

<div align="center">

# Parse. Compile. Execute.

_Ouro is a self-hosted Luau 0.750 lexer, lossless parser, bytecode compiler, and sandboxed register VM written in pure `--!strict` Luau. It runs on Roblox and standalone Luau without FFI, `loadstring`, or native code-loading services._

[![CI](https://img.shields.io/github/actions/workflow/status/kohltastrophe/ouro/ci.yml?label=CI&style=for-the-badge)](https://github.com/kohltastrophe/ouro/actions/workflows/ci.yml) [![Coverage](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/kohltastrophe/ouro/badges/coverage.json&style=for-the-badge)](https://github.com/kohltastrophe/ouro/actions/workflows/ci.yml) [![Upstream](https://img.shields.io/github/actions/workflow/status/kohltastrophe/ouro/upstream.yml?label=Upstream&style=for-the-badge)](https://github.com/kohltastrophe/ouro/actions/workflows/upstream.yml) [![Luau 0.750](https://img.shields.io/badge/Luau-0.750-00A2FF?style=for-the-badge)](https://github.com/kohltastrophe/ouro/blob/main/UPSTREAM.json) [![License](https://img.shields.io/github/license/kohltastrophe/ouro?style=for-the-badge)](https://github.com/kohltastrophe/ouro/blob/main/LICENSE.md) [![GitHub Release](https://img.shields.io/github/v/release/kohltastrophe/ouro?style=for-the-badge)](https://github.com/kohltastrophe/ouro/releases)

---

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-execute-dark.svg">
  <img src="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-execute.svg" alt="Execute in a sandbox">
</picture>

<div align="left">

Run untrusted Luau code safely in a few lines with [`Ouro.run`](https://ouro.kohl.gg/api/Ouro#run), or build a reusable policy handle with [`Ouro.sandbox`](https://ouro.kohl.gg/api/Ouro#sandbox-1). Both default to the `"balanced"` safety preset (isolated pure-Luau libraries, instruction/call/time budgets, string/table/pattern/memory limits, and ignored compiler directives). `Ouro.run` and `sandbox:run` / `sandbox:eval` return `pcall`-style `(ok, ...resultsOrErr)` tuples so guest errors never crash the host.

```luau
--!strict
local Ouro = require("./ouro")

-- One-shot safe execution (isolated env + default budgets & resource limits)
local ok, result = Ouro.run("local x = ...; return x * 2 + 2", {
	preset = "strict",
}, 20)
assert(ok and result == 42)

-- Reusable policy with host APIs and per-script isolated forks
local base = Ouro.sandbox({
	preset = "strict",
	globals = { clamp = math.clamp },
})
local playerEnv = base:fork()
local runOk, value = playerEnv:run("return clamp(150, 0, 100)")
assert(runOk and value == 100)
```

To execute trusted or pre-budgeted code without preset limits, use [`Ouro.load`](https://ouro.kohl.gg/api/Ouro#load), [`Ouro.VM.loadBytecode`](https://ouro.kohl.gg/api/VM#loadbytecode), or [`Ouro.VM.loadProto`](https://ouro.kohl.gg/api/VM#loadproto). They run on the 3-tier `@native` VM (Tier-1 direct host-frame VM, Tier-2 guarded threaded VM with coverage, and Tier-3 line/breakpoint dispatch) unless you opt into budgets or hooks. See [Sandboxed VM](https://ouro.kohl.gg/guide/pipeline/vm), [Security & Sandbox](https://ouro.kohl.gg/guide/pipeline/security), and the [Cookbook](https://ouro.kohl.gg/guide/cookbook/untrusted-scripts).

</div>

---

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-parse-dark.svg">
  <img src="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-parse.svg" alt="Parse without loss">
</picture>

<div align="left">

[`Ouro.parse`](https://ouro.kohl.gg/api/Ouro#parse) lowers Luau syntax, type annotations, and `.d.luau` declarations into flat numeric arenas with zero-based half-open byte offsets. Slice node source with `parsed:text(nodeId)`, format human-readable diagnostics with `parsed:formatDiagnostics()`, enable `lossless = true` for exact `reconstruct()` output, materialize nested tables with `parsed:toTables()` / [`Ouro.Ast.toTables`](https://ouro.kohl.gg/api/Ast#totables), or reprint modified ASTs with `parsed:print()` / [`Ouro.Ast.print`](https://ouro.kohl.gg/api/Ast#print).

```luau
--!strict
local Ouro = require("./ouro")

local source = "-- keep comments\nlocal x: number = 20 + 22\nreturn x"
local parsed = Ouro.parse(source, { profile = "studio", lossless = true })

if parsed.status == "ok" then
	assert(parsed:kindName(parsed.root) == "AstStatBlock")
	assert(parsed:reconstruct() == source)
else
	print(parsed:formatDiagnostics())
end
```

See [Parsing & AST](https://ouro.kohl.gg/guide/pipeline/parsing) for `Profiles`, `parseExpression`, `parseType`, and cooperative yielding with `Ouro.newContext`.

</div>

---

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-compile-dark.svg">
  <img src="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-compile.svg" alt="Compile to Luau bytecode">
</picture>

<div align="left">

```luau
--!strict
local Ouro = require("./ouro")

local bytecode = assert(Ouro.compile("local a, b = ...\nreturn a * b + 2", {
	optimizationLevel = 2,
}))

local listing = assert(Ouro.Bytecode.disassemble(bytecode))
assert(#listing > 0)
```

[`Ouro.compile`](https://ouro.kohl.gg/api/Ouro#compile) emits binary Luau bytecode (`v14` default, `v100` for classes) across optimization levels `0`, `1`, and `2`, matching upstream constant folding, builtin fastcalls, inlining, and loop specialization. [`Ouro.Bytecode`](https://ouro.kohl.gg/api/Bytecode) includes `serialize`, `deserialize`, `verify` (`v3`–`v14`), and `disassemble`, all returning uniform `(value?, err?)` tuples. See [Compiling & Bytecode](https://ouro.kohl.gg/guide/pipeline/compiling).

</div>

---

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-fast-dark.svg">
  <img src="https://raw.githubusercontent.com/kohltastrophe/ouro/main/.github/img/h3-fast.svg" alt="Run fast in pure Luau">
</picture>

<a href="https://ouro.kohl.gg/guide/benchmarks">
  <img src="https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart-small.svg" width="100%" alt="Ouro vs LuauCompila vs Finu vs LuauCeption geometric-mean benchmark comparison">
</a>

<div align="left">

Ouro executes bytecode on a 3-tier `@native` register VM: Tier-1 direct host-frame execution for clean unbounded modules, Tier-2 guarded block-threaded execution for budgets and coverage, and Tier-3 bytecode dispatch for line and breakpoint hooks. Root `require` loads types and a thin facade, deferring `Parser`, `Compiler`, `Bytecode`, and `VM` until accessed.

The `benchmark` job in `.github/workflows/ci.yml` verifies host parity across all `186` workloads and enforces `<= 2.5x` raw and `<= 2.0x` host-normalized perturbation cliffs across `18` anti-gaming pairs. It then runs 3-round interleaved `-O2` interpreter execution, `--codegen -O2`, O2 compilation, and cold startup against `LuauCompila`, `Finu`, and `LuauCeption`. See [Benchmarks](https://ouro.kohl.gg/guide/benchmarks) for full charts, numbers, and methodology.

</div>

</div>

---

## Pipeline & Entrypoint Guide

```text
Luau Source ──▶ Ouro.parse ──▶ ParseResult (Flat Arena)
                                      │
                   ┌──────────────────┴──────────────────┐
                   ▼                                     ▼
            Ouro.compile                      Ouro.Compiler.compileProto
       Binary Bytecode (v14 / v100)                 ProtoModule IR
                   │                                     │
                   └──────────────┬──────────────────────┘
                                  ▼
              Ouro.Bytecode.verify (v3–v14 VM input)
                                  │
                                  ▼
        Ouro.run / sandbox:run / sandbox:load / Ouro.load / VM.load*
```

| Goal | Recommended API | Return Contract |
| :--- | :--- | :--- |
| Run untrusted text once with safe defaults | [`Ouro.run`](https://ouro.kohl.gg/api/Ouro#run) | `(ok, ...resultsOrErr)` |
| Evaluate a single Luau expression safely | [`Ouro.eval`](https://ouro.kohl.gg/api/Ouro#eval) | `(ok, ...resultsOrErr)` |
| Run many scripts under a shared policy & host APIs | [`Ouro.sandbox`](https://ouro.kohl.gg/api/Ouro#sandbox-1) (`:fork`, `:run`, `:eval`, `:load`, `:reset`) | `Sandbox` handle |
| Load source or bytecode on the 3-tier VM without preset limits | [`Ouro.load`](https://ouro.kohl.gg/api/Ouro#load) | `(fn?, err?)` |
| Execute precompiled bytecode without loading the compiler | [`Ouro.VM.loadBytecode`](https://ouro.kohl.gg/api/VM#loadbytecode) / [`loadProto`](https://ouro.kohl.gg/api/VM#loadproto) | `(fn?, err?)` |
| Compile source or `ParseResult` to binary bytecode | [`Ouro.compile`](https://ouro.kohl.gg/api/Ouro#compile) / [`Ouro.compileResult`](https://ouro.kohl.gg/api/Ouro#compileresult-1) | `(bytecode?, err?)` / `CompileResult` |
| Parse scripts, expressions, types, or `.d.luau` files | [`Ouro.parse`](https://ouro.kohl.gg/api/Ouro#parse) / [`parseExpression`](https://ouro.kohl.gg/api/Ouro#parseexpression) / [`parseType`](https://ouro.kohl.gg/api/Ouro#parsetype) | `ParseResult` |
| Verify, decode, serialize, or disassemble bytecode | [`Ouro.Bytecode`](https://ouro.kohl.gg/api/Bytecode) | `(okOrValue?, err?)` |

## Features

- **Safe-by-default sandboxes & presets:** Choose `"strict"`, `"balanced"`, or `"trusted"` in [`Ouro.PRESETS`](https://ouro.kohl.gg/api/Ouro#presets), classify failures with [`Ouro.classifyError`](https://ouro.kohl.gg/api/Ouro#classifyerror), expose custom host globals, fork isolated per-script overlays with independent `PCG32` `math.random` state, and reset budgets between runs via [`Ouro.sandbox`](https://ouro.kohl.gg/api/Ouro#sandbox-1).
- **Arena parser, lossless reconstruction & AST printer:** Parse scripts, expressions, type packs, and `.d.luau` files, slice node text with `:text()`, render caret diagnostics with `:formatDiagnostics()`, preserve exact bytes with `lossless = true`, and print or traverse ASTs via [`Ouro.parse`](https://ouro.kohl.gg/api/Ouro#parse) and [`Ouro.Ast`](https://ouro.kohl.gg/api/Ast).
- **Grammar profiles & strict flags:** Switch between `upstream`, `studio`, and `experimental` presets or toggle individual syntax flags via [`Ouro.Profiles`](https://ouro.kohl.gg/api/Profiles).
- **Full O0–O2 bytecode compiler:** Inline functions, fold builtins and constants, emit builtin fastcalls (`FASTCALL*`, `FASTPCALL`), vector constructors, and `@native` proto flags, enforce `maxInstructions` and `allowDirectives`, and verify or inspect bytecode (`v3`–`v14`, `v100` classes) through [`Ouro.Compiler`](https://ouro.kohl.gg/api/Compiler) and [`Ouro.Bytecode`](https://ouro.kohl.gg/api/Bytecode).
- **Isolated register VM & tooling hooks:** Enforce instruction, call, timeout, string, table, buffer, pattern-step, and memory caps, intercept global reads and writes, collect line coverage, and attach stack/upvalue debuggers via [`Ouro.VM`](https://ouro.kohl.gg/api/VM).

## Installation

Install `kohltastrophe/ouro` with [Wally](https://wally.run) or [pesde](https://pesde.dev) (Roblox, via Wally compatibility), download `Ouro.rbxm` or `Ouro-<version>-package.zip` from [GitHub Releases](https://github.com/kohltastrophe/ouro/releases) and place the module in `ReplicatedStorage`, sync `src` directly with Rojo, or pull the runtime-only [`dist` branch](https://github.com/kohltastrophe/ouro/tree/dist) via `git subtree`. Standalone Luau callers can require the repository root directly (`require("./ouro")`).

```sh
# pesde (Roblox)
pesde add wally#kohltastrophe/ouro
```

Read **[Getting Started](https://ouro.kohl.gg/guide/introduction/getting-started)**, browse the **[Cookbook](https://ouro.kohl.gg/guide/cookbook/untrusted-scripts)**, or open the **[API Reference](https://ouro.kohl.gg/api/)**.

## Acknowledgments

Ouro translates lexer, parser, compiler, bytecode, and VM algorithms and confusable mappings from official [Luau](https://github.com/luau-lang/luau), pinned to `0.750` ([`d87dca3`](https://github.com/luau-lang/luau/tree/d87dca357ec377579c12e68651356f7d08fbedfb)) in [`UPSTREAM.json`](https://github.com/kohltastrophe/ouro/blob/main/UPSTREAM.json). Arena storage, public APIs, the lossless lexical tape, sandbox presets, and coroutine checkpointing are adaptations for this pure-Luau port.

## Sponsors

Ouro is free and [MIT-licensed](https://github.com/kohltastrophe/ouro/blob/main/LICENSE.md). If Ouro is useful to you or your team, you can support its development through [GitHub Sponsors](https://github.com/sponsors/kohltastrophe) or [Ko-fi](https://ko-fi.com/kohltastrophe).

<p align="center">
  <a href="https://github.com/sponsors/kohltastrophe"><picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/badges/sponsor-github-dark.svg" /><img src="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/badges/sponsor-github-light.svg" alt="GitHub Sponsors" width="390" /></picture></a><a href="https://ko-fi.com/kohltastrophe"><picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/badges/sponsor-kofi-dark.svg" /><img src="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/badges/sponsor-kofi-light.svg" alt="Ko-fi" width="390" /></picture></a>
</p>

<p align="center">
  <a href="https://kohltastrophe.github.io/kohltastrophe/sponsors.svg"><picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/badges/sponsors-dark.svg" /><img src="https://raw.githubusercontent.com/kohltastrophe/kohltastrophe/badges/sponsors-light.svg" alt="Sponsors" /></picture></a>
</p>
