---
title: Compiling & Bytecode
description: Lower ASTs to O0–O2 Luau bytecode and inspect, verify, serialize, or decode bytecode payloads.
outline: deep
sidebar_position: 2
---

# Compiling & Bytecode

[`Ouro.compile`](/api/Ouro#compile) lowers Luau source code or an existing `ParseResult` into binary Luau bytecode (`v14` default, or `v100` for classes) across optimization levels `0`, `1`, and `2`.

```text
Source / ParseResult ──▶ Ouro.Compiler (O0 / O1 / O2, folding, inlining)
                           ├──▶ ProtoModule IR (compileProto / builder:toProtoModule)
                           │      ├──▶ VM.loadProto()
                           │      └──▶ Bytecode.serialize(encoder?) ──┐
                           └──▶ Binary Bytecode (v14 / v100) ◀────────┘
                                  ├──▶ Bytecode.verify / deserialize / disassemble
                                  └──▶ VM.loadBytecode(decoder?)
```

```luau
--!strict
local Ouro = require("./ouro")

local bytecode, err = Ouro.compile("local a, b = ...\nreturn a * b + 2", {
	optimizationLevel = 2,
	debugLevel = 1,
})

if bytecode then
	local listing, disErr = Ouro.Bytecode.disassemble(bytecode)
	assert(listing ~= nil, disErr)
	assert(#listing > 0)
else
	print(err)
end
```

## Compiling from an Arena & Inspecting IR

Use [`Ouro.compileResult`](/api/Ouro#compileresult-1) when you want structured diagnostics, compiler remarks, or `BytecodeBuilder` IR (`builder:toProtoModule()`). Passing an existing `ParseResult` skips reparsing. Its `arena` and `lineStarts` remain unmodified, even when frozen:

```luau
--!strict
local Ouro = require("./ouro")

local parsed = Ouro.parse("local x = 1 + 2\nreturn x")
local result = Ouro.compileResult(parsed, {
	optimizationLevel = 2,
	dumpFlags = Ouro.Bytecode.DumpFlags.Code + Ouro.Bytecode.DumpFlags.Remarks,
})

if result.status == "ok" and result.builder then
	local dump = result.builder:dumpEverything()
	local ir = result.builder:toProtoModule()
	assert(#dump > 0 and #ir.protos == 1)
else
	print(result.error, result:formatDiagnostics())
end
```

If you plan to pass compiled code straight to [`Ouro.load`](/api/Ouro#load) or `VM.loadProto` without needing binary bytes, call [`Ouro.Compiler.compileProto`](/api/Compiler#compileproto) to skip binary serialization altogether:

```luau
--!strict
local Ouro = require("./ouro")

local protoModule, compileErr = Ouro.Compiler.compileProto("return 6 * 7", {
	optimizationLevel = 2,
})
assert(protoModule ~= nil, compileErr)

local fn = assert(Ouro.VM.loadProto(protoModule))
assert(fn() == 42)
```

> [!NOTE]
> `ProtoModule` IR always uses unencoded canonical opcodes. `CompileOptions.encoder` only applies during binary bytecode serialization (`Ouro.compile` and `Ouro.compileResult(...).bytecode`), so `Ouro.Compiler.compileProto` accepts `CompileProtoOptions` and rejects `encoder`.

## Optimization, Directives & Host Callbacks

Configure vector constructor specialization, disabled fastcalls, compiler flags (`Ouro.Compiler.CompilerFlags`), bytecode size caps (`maxInstructions`), directive policy (`allowDirectives`), and compile-time library member folding through `CompileOptions`:

```luau
--!strict
local Ouro = require("./ouro")
local Bytecode = Ouro.Bytecode

local bytecode = assert(Ouro.compile("return Vector3.new(1, 2, 3), Env.ANSWER + math.sin(0)", {
	optimizationLevel = 2,
	vectorLib = "Vector3",
	vectorCtor = "new",
	vectorType = "Vector3",
	disabledBuiltins = { "math.sin" },
	librariesWithKnownMembers = { "Env" },
	libraryMemberTypeCb = function(_lib, _member)
		return Bytecode.Types.LBC_TYPE_NUMBER
	end,
	libraryMemberConstantCb = function(_lib, member): Ouro.CompileConstant?
		if member == "ANSWER" then
			return { type = "number", value = 42 }
		end
		return nil
	end,
}))
assert(#bytecode > 0)
```

| Option | Default / Behavior |
| :--- | :--- |
| `optimizationLevel` | `1` (`0` = unoptimized, `1` = constant folding, fastcalls, and upvalues, `2` = inlining and loop unrolling). |
| `debugLevel` | `1` (`0` = stripped, `1` = line info and function names, `2` = local and upvalue debug tables). |
| `typeInfoLevel` | `0` (`0` = user-annotated functions only, `1` = emit type info for all functions). |
| `coverageLevel` | `0` (`0` = disabled, `1` = statements, `2` = statements and expressions). |
| `vectorLib` / `vectorCtor` / `vectorType` | Optional vector constructor lowering (for example `"Vector3"`, `"new"`, `"Vector3"`). |
| `vectorPrecision` | `0` (`0` = 32-bit float vectors, `1` = 64-bit doubles). |
| `mutableGlobals` | Optional `{ string }` list excluded from immutable builtin optimization. |
| `userdataTypes` | Optional `{ string }` list of host userdata type names for type info. |
| `librariesWithKnownMembers` | Optional `{ string }` libraries eligible for compile-time member callbacks. |
| `libraryMemberTypeCb` | `(library: string, member: string) -> number` returning `Ouro.Bytecode.Types` tags (`0..255`). |
| `libraryMemberConstantCb` | `(library: string, member: string) -> CompileConstant?` constant folder. |
| `disabledBuiltins` | Optional `{ string }` builtin names or wildcards (`"math.*"`, `"*"`) excluded from fastcalls. |
| `encoder` | Optional `BytecodeEncoder` (`(opcode: number) -> number` or `{ encode: (self, code) -> () }`). |
| `dumpFlags` | Bitmask of `Ouro.Bytecode.DumpFlags` for disassembly and remarks on `CompileResult.builder`. |
| `flags` | Optional compiler overrides matching `Ouro.Compiler.CompilerFlags`. |
| `parse` | Optional `ParseOptions` forwarded when compiling source text. |
| `maxInstructions` | Maximum total instruction words emitted across all protos (default `2,000,000`). |
| `allowDirectives` | Controls whether `--!optimize`, `--!native`, and `@native` directives are honored; when `false`, all three directives are ignored completely (default `true` in `compile` and `load`; `false` in `"strict"` and `"balanced"` sandboxes). |

## Bytecode Codec & Disassembly {#bytecode-codec-and-disassembly}

[`Ouro.Bytecode`](/api/Bytecode) works standalone without requiring the compiler module. Use it to verify untrusted `v3`–`v14` payloads, decode or re-encode `ProtoModule` tables, disassemble listings, and apply custom opcode codecs.

```luau
--!strict
local Ouro = require("./ouro")
local Bytecode = Ouro.Bytecode

-- Custom opcode encoding/decoding (for Roblox wire formats or custom loaders)
local function xorOpcode(op: number): number
	return bit32.bxor(op, 0x5A)
end

local encoded = assert(Ouro.compile("return 21 * 2", { encoder = xorOpcode }))

local valid, verifyErr = Bytecode.verify(encoded, xorOpcode)
assert(valid, verifyErr)

local protoModule = assert(Bytecode.deserialize(encoded, xorOpcode))
local canonical = assert(Bytecode.serialize(protoModule))
local listing = assert(Bytecode.disassemble(canonical, {
	flags = Bytecode.DumpFlags.Code + Bytecode.DumpFlags.Constants,
}))
assert(#listing > 0)
```

`deserialize` and `serialize` preserve per-proto `feedback` vectors and `costModelLo`/`costModelHi` metadata when present (encoding `cost = 0` and an empty feedback vector when omitted). All four codec operations (`verify`, `deserialize`, `serialize`, and `disassemble`) follow the same `(okOrValue?, err?)` return contract on corrupt or malformed input. Invalid caller argument types throw immediately.

For low-level inspection, `Ouro.Bytecode` also exports instruction decoders (`insnOp`, `insnA`, `insnB`, `insnC`, `insnD`, `insnE`), hash/import helpers (`getStringHash`, `getImportId`, `decomposeImportId`, `decodeLineInfo`, `encodeError`, `decodeError`), and constant tables (`Opcodes`, `opcodeNames`, `opLengths`, `Builtins`, `builtinNames`, `Tags`, `Types`, `Captures`, `ProtoFlags`, `FeedbackTypes`, and `DumpFlags`).
