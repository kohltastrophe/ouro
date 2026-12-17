---
layout: home

hero:
  name: "Ouro"
  text: "Self-hosted Luau in pure Luau."
  tagline: "Parse. Compile. Execute."
  image:
    src: /logo.svg
    alt: Ouro
  actions:
    - theme: brand
      text: Getting Started
      link: /guide/introduction/getting-started
    - theme: alt
      text: Cookbook
      link: /guide/cookbook/untrusted-scripts
    - theme: alt
      text: API Reference
      link: /api/
    - theme: alt
      text: GitHub
      link: https://github.com/kohltastrophe/ouro
---

## Execute <span>in a sandbox</span>

Run untrusted scripts safely in one call with [`Ouro.run`](/api/Ouro#run), or build a reusable policy with [`Ouro.sandbox`](/api/Ouro#sandbox-1). Built-in `"strict"`, `"balanced"`, and `"trusted"` presets configure library allowlists, instruction/call/time limits, memory and pattern caps, and ignored compiler directives explicitly. See [Sandboxed VM](/guide/pipeline/vm) and [Security & Sandbox](/guide/pipeline/security).

```luau
--!strict
local Ouro = require("./ouro")

local ok, result = Ouro.run("local x = ...; return x * 2 + 2", {
	preset = "strict",
}, 20)
assert(ok and result == 42)

local base = Ouro.sandbox({
	preset = "strict",
	globals = { clamp = math.clamp },
})
local playerEnv = base:fork()
local runOk, clamped = playerEnv:run("return clamp(150, 0, 100)")
assert(runOk and clamped == 100)
```

## Parse <span>without loss</span>

[`Ouro.parse`](/api/Ouro#parse) lowers Luau syntax, type annotations, and `.d.luau` declarations into flat numeric arenas with zero-based byte offsets. Slice node source with `parsed:text(nodeId)`, format caret diagnostics with `parsed:formatDiagnostics()`, enable `lossless = true` for exact `reconstruct()` output, print modified ASTs with `parsed:print()` / [`Ouro.Ast.print`](/api/Ast#print), or walk nodes without allocating nested tables. See [Parsing & AST](/guide/pipeline/parsing).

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

## Compile <span>to Luau bytecode</span>

[`Ouro.compile`](/api/Ouro#compile) emits binary Luau bytecode (`v14` default, `v100` for classes) across optimization levels `0`, `1`, and `2` with constant folding, builtin fastcalls, inlining, and loop specialization. [`Ouro.Bytecode`](/api/Bytecode) includes `serialize`, `deserialize`, `verify` (`v3`–`v14`), and `disassemble`. See [Compiling & Bytecode](/guide/pipeline/compiling).

```luau
--!strict
local Ouro = require("./ouro")

local bytecode = assert(Ouro.compile("local a, b = ...\nreturn a * b + 2", {
	optimizationLevel = 2,
}))

local listing = assert(Ouro.Bytecode.disassemble(bytecode))
assert(#listing > 0)
```

## Run fast <span>in pure Luau</span>

Ouro executes bytecode on a 3-tier `@native` register VM: Tier-1 direct host-frame execution for clean unbounded modules, Tier-2 guarded block-threaded execution for budgets and coverage, and Tier-3 bytecode dispatch for line and breakpoint hooks. Both interpreter and codegen workloads stay fast while submodules load on first access. See [Benchmarks](/guide/benchmarks) for `-O2` and `--codegen -O2` breakdowns against LuauCompila, Finu, and LuauCeption.

<a href="/guide/benchmarks"><img src="https://raw.githubusercontent.com/kohltastrophe/ouro/assets/chart-small.svg" width="100%" alt="Ouro vs LuauCompila vs Finu vs LuauCeption comparison benchmark"></a>
