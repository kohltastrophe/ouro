--!strict
--[[
Low-level Luau 0.750 register VM, isolated environments, execution budgets, and debug hooks (`Ouro.VM`).
Executes verified bytecode across three tiers: a direct host-frame VM for unguarded chunks, a block-threaded VM for guarded, hooked (`onCall`/`onReturn`), or coverage-instrumented chunks, and a bytecode dispatch loop when `onLine` or `onBreak` hooks are active.
For high-level safe execution (`run`, `eval`, `sandbox`, `load`, `PRESETS`, `classifyError`), use top-level `Ouro`.

```luau
local Ouro = require("./ouro")

local bytecode = assert(Ouro.compile("return math.abs(-42)"))
local env = Ouro.VM.createEnvironment({ libraries = { "base", "math" }, readOnly = true })
assert(env.os == nil and table.isfrozen(env))
local fn = assert(Ouro.VM.loadBytecode(bytecode, { env = env, instructionLimit = 10_000 }))
assert(fn() == 42)
```

[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm)
]]
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local HostEnv = require("@self/Internal/HostEnv")
local Loader = require("@self/Internal/Loader")
local RuntimeEnv = require("@self/Internal/RuntimeEnv")
local Types = require("./Types")

RuntimeEnv.registerCallerErrorSource()

--- @ignore
type LoadOptions = Types.LoadOptions

-- Preload core VM execution submodules on Roblox so destroying a cloned package after requiring Ouro.VM stays safe.
if HostEnv.isRoblox then
	Loader.getVerifierMod()
	Loader.getDirectMod()
	Loader.getThreadedMod()
end

return table.freeze({
	--[[
	Deserializes, statically verifies, and instantiates binary Luau bytecode (`string` or `buffer`), returning `(fn, nil)` or `(nil, err)`.
	Throws a caller-framed error if `bytecode` or `options` is invalid, or if `mode = "text"` or `compile` is provided.

	```luau
	local Ouro = require("./ouro")

	local bytecode = assert(Ouro.compile("return 20 + 22"))
	local fn = assert(Ouro.VM.loadBytecode(bytecode))
	assert(fn() == 42)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#precompiled-loading-coverage-debugging)
	]]
	loadBytecode = Loader.loadBytecode,
	--[[
	Verifies and instantiates an in-memory `ProtoModule`, returning `(fn, nil)` or `(nil, err)`.
	Throws a caller-framed error if `protoModule` or `options` is invalid, or if `mode = "text"`, `decoder`, or `compile` is provided.

	```luau
	local Ouro = require("./ouro")

	local mod = assert(Ouro.Compiler.compileProto("return 20 + 22"))
	local fn = assert(Ouro.VM.loadProto(mod))
	assert(fn() == 42)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#precompiled-loading-coverage-debugging)
	]]
	loadProto = Loader.loadProto,
	--[[
	Creates an isolated global environment table with pure-Luau standard libraries and an independent `0.750` `PCG32` `math.random` instance.
	Pass `options.globals` to inject custom globals or host APIs.

	```luau
	local Ouro = require("./ouro")

	local env = Ouro.VM.createEnvironment({
		globals = { greet = function(n: string) return "hi " .. n end },
		libraries = { "base" },
	})
	local fn = assert(Ouro.load("return greet('world')", { env = env }))
	assert(fn() == "hi world")
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#manual-environments-vm-createenvironment-vm-forkenvironment)
	]]
	createEnvironment = RuntimeEnv.createEnvironment,
	--[[
	Creates a writable per-chunk overlay table backed read-only by `baseEnv` with isolated `PCG32` RNG state.

	```luau
	local Ouro = require("./ouro")

	local base = Ouro.VM.createEnvironment({ globals = { sharedVal = 40 } })
	local fork = Ouro.VM.forkEnvironment(base, { delta = 2 })
	local fn = assert(Ouro.load("return sharedVal + delta", { env = fork }))
	assert(fn() == 42)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#manual-environments-vm-createenvironment-vm-forkenvironment)
	]]
	forkEnvironment = RuntimeEnv.sandbox,
	--[[
	Formats a guest VM stack trace matching upstream `luaL_traceback`.

	[Open Documentation](https://ouro.kohl.gg/guide/cookbook/debugging-and-coverage#inspecting-upvalues-guest-stack-traces)
	]]
	traceback = RuntimeEnv.vmTraceback,
	--[[
	Returns per-proto line execution counts for a VM closure (empty array when compiled with `coverageLevel` `0`), or `nil` for non-VM functions.

	```luau
	local Ouro = require("./ouro")

	local fn = assert(Ouro.load("local x = 1\nreturn x + 1", { compile = { coverageLevel = 1 } }))
	assert(fn() == 2)
	local entries = assert(Ouro.VM.getCoverage(fn))
	assert(entries[1].totalHits > 0)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/cookbook/debugging-and-coverage#collecting-line-coverage-coveragelevel)
	]]
	getCoverage = RuntimeEnv.vmGetCoverage,
	--[[
	Clones a VM closure sharing upvalue references with optional `LoadOptions` overrides (including `env` and `resourceLimits`), returning `nil` for non-VM functions.
	Throws a caller-framed error if `options` is invalid. When `options.resourceLimits` is omitted, limits from the original context and target environment are tightened element-wise (`math.min`).

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#precompiled-loading-coverage-debugging)
	]]
	cloneFunction = (function(fn: (...any) -> ...any, options: LoadOptions?): ((...any) -> ...any)?
		return Loader.getThreadedMod().cloneFunction(fn, options)
	end) :: (fn: (...any) -> ...any, options: LoadOptions?) -> ((...any) -> ...any)?,
	--[[
	Inspects captured upvalues (`1`-based) on a VM closure, returning `nil` for non-VM functions.

	[Open Documentation](https://ouro.kohl.gg/guide/cookbook/debugging-and-coverage#inspecting-upvalues-guest-stack-traces)
	]]
	getUpvalues = RuntimeEnv.vmGetUpvalues,
	--[[
	Mutates an open or closed upvalue slot (`1`-based) on a VM closure, returning `true` on success or `false` for non-VM functions or out-of-range `index`.

	[Open Documentation](https://ouro.kohl.gg/guide/cookbook/debugging-and-coverage#inspecting-upvalues-guest-stack-traces)
	]]
	setUpvalue = RuntimeEnv.vmSetUpvalue,
	--[[
	Resets the instruction counter, memory counter, and lazy `timeout` timer for the module context owning `fn`, returning `true` for a VM closure or `false` for non-VM functions.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#execution-guards)
	]]
	resetBudget = RuntimeEnv.vmResetBudget,
})
