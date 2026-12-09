---
title: Overview
description: An introduction to Ouro, a self-hosted Luau 0.749 parser, compiler, and sandboxed register VM in pure Luau.
outline: deep
sidebar_position: 1
---

# Overview

Ouro is a self-hosted Luau `0.749` lexer, lossless parser, bytecode compiler, and sandboxed register VM written in pure `--!strict` Luau. It runs in Roblox and standalone Luau without `loadstring`, FFI, or native plugins.

```luau
--!strict
local Ouro = require("./ouro")

local ok, result = Ouro.run("local x = ...; return x * 2 + 2", {
	preset = "strict",
}, 20)
assert(ok and result == 42)
```

## Pipeline Architecture

```text
Luau Source ──▶ Ouro.parse ──▶ ParseResult (Flat Arena)
                                      │
                                      ▼
                               Ouro.compile ──▶ Binary Bytecode (v3–v14) / ProtoModule
                                                       │
                                                       ▼
                               Ouro.Bytecode.verify ──▶ Ouro.run / Ouro.sandbox / Ouro.load
```

Each stage can be used independently. Precompiled bytecode never loads the parser or compiler, and parsing or compiling never loads the VM.

## Which API Should I Use?

| Use Case | Entrypoint | Default Safety / Speed |
| :--- | :--- | :--- |
| Run untrusted text once | [`Ouro.run`](/api/Ouro#run) | Safe by default (`"balanced"` preset), returns `(ok, ...)` |
| Evaluate a single Luau expression | [`Ouro.eval`](/api/Ouro#eval) | Safe by default (`"balanced"` preset), wraps expression text as `return <expression>` |
| Run multiple scripts under one policy | [`Ouro.sandbox`](/api/Ouro#sandbox-1) | Safe by default, reusable `:run` / `:eval` / `:load` / `:fork` / `:reset` |
| Load trusted or custom-guarded chunks | [`Ouro.load`](/api/Ouro#load) | Isolated env, `@native` block-threaded VM + host-loop compiler without preset limits |
| Run precompiled binary or IR | [`Ouro.VM.loadBytecode`](/api/VM#loadbytecode) / [`loadProto`](/api/VM#loadproto) | Skips parser and compiler completely |
| Compile source or AST to bytecode | [`Ouro.compile`](/api/Ouro#compile) / [`Ouro.compileResult`](/api/Ouro#compileresult-1) | O0–O2 compiler matching Luau `0.749` |
| Parse, lint, or rewrite source | [`Ouro.parse`](/api/Ouro#parse) / [`parseExpression`](/api/Ouro#parseexpression) / [`parseType`](/api/Ouro#parsetype) | Flat numeric arena, `:text()`, `:formatDiagnostics()`, `:reconstruct()` |
| Verify, decode, or disassemble bytecode | [`Ouro.Bytecode`](/api/Bytecode) | Uniform `(okOrValue?, err?)` contract across `v3`–`v14` |

See [Choosing an Entrypoint](/guide/cookbook/choosing-an-entrypoint) for side-by-side trade-offs against Roblox `loadstring`, Finu, Fiu, and LuauCeption.

## Core Principles

### 1. Pure & Portable Luau

Every stage from lexing through VM execution runs in standard `--!strict` Luau on both Roblox and standalone Luau hosts. Differential conformance suites verify parser, compiler, bytecode, and VM parity against pinned upstream C++ `0.749`. Type inference, incremental reparsing, and native machine code generation stay outside this package.

### 2. Safe High-Level Defaults, Uncoupled Low-Level Primitives

[`Ouro.run`](/api/Ouro#run), [`Ouro.eval`](/api/Ouro#eval), and [`Ouro.sandbox`](/api/Ouro#sandbox-1) apply explicit named presets (`"strict"`, `"balanced"`, `"trusted"` in [`Ouro.PRESETS`](/api/VM#presets)) so untrusted execution has budgets, allocation limits, and directive clamping without boilerplate. Low-level [`Ouro.load`](/api/Ouro#load), [`VM.loadBytecode`](/api/VM#loadbytecode), and [`VM.loadProto`](/api/VM#loadproto) stay uncoupled and execute on the `@native` block-threaded closure VM and host-loop compiler without preset limits unless you configure budgets or hooks explicitly.

### 3. Flat Arenas & Lossless Reconstruction

The parser writes syntax nodes into flat numeric Structure-of-Arrays buffers (`kinds`, `starts`, `finishes`) using zero-based half-open byte offsets, so traversing large scripts does not build nested node tables. Opting into `lossless = true` records a compact lexical tape for exact `reconstruct()` output, and `ParseResult` includes `:text(nodeId)`, `:formatDiagnostic(diag)`, and `:formatDiagnostics()` for tooling.

### 4. Lazy Submodule Loading

Requiring the root module loads types and a thin lazy loader facade. Heavy submodules (`Ast`, `Profiles`, `Tokens`, `Kinds`, `Compiler`, `Bytecode`, `VM`, and `PRESETS`) load on first property access and cache on the package table, keeping cold `require` fast when you only use part of the pipeline.

> [!NOTE]
> When cloning Ouro's `ModuleScript` in Roblox Studio, keep the cloned instance parented until every needed submodule has been accessed. On Roblox, core VM execution submodules preload when `Ouro.VM` is required, so destroying a cloned package after requiring `Ouro.VM` stays safe for precompiled bytecode.

## Where to Go Next

Begin with [Getting Started](/guide/introduction/getting-started) to install Ouro and run your first sandboxed script, or open the [Cookbook](/guide/cookbook/untrusted-scripts) for task-focused Roblox and tooling recipes. For deep stage-by-stage references, read [Parsing & AST](/guide/pipeline/parsing), [Compiling & Bytecode](/guide/pipeline/compiling), [Sandboxed VM](/guide/pipeline/vm), and [Security & Sandbox](/guide/pipeline/security), or compare runtime performance in [Benchmarks](/guide/benchmarks).
