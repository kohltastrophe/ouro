--!strict
--[[
Low-level Luau 0.750 compiler IR and flag defaults (`Ouro.Compiler`).
For standard source-to-bytecode compilation, use top-level `Ouro.compile` or `Ouro.compileResult`.

```luau
local Ouro = require("./ouro")

local mod = assert(Ouro.Compiler.compileProto("return 20 + 22"))
local fn = assert(Ouro.VM.loadProto(mod))
assert(fn() == 42)
```

[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling)
]]

local CompilerImpl = require("./Internal/Compiler")

return table.freeze({
	--[[
	Default Luau 0.750 compiler flags, overridable per call through `CompileOptions.flags`.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#optimization-directives-host-callbacks)
	]]
	CompilerFlags = CompilerImpl.CompilerFlags,
	--[[
	Compiles Luau source or a `ParseResult` directly into an in-memory `ProtoModule` without binary serialization, returning `(protoModule, nil)` or `(nil, err)`.
	Throws if `CompileOptions.encoder` is provided because `ProtoModule` represents unencoded IR.

	```luau
	local Ouro = require("./ouro")

	local mod = assert(Ouro.Compiler.compileProto("return 20 + 22"))
	local fn = assert(Ouro.VM.loadProto(mod))
	assert(fn() == 42)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#compiling-from-an-arena-inspecting-ir)
	]]
	compileProto = CompilerImpl.compileProto,
})
