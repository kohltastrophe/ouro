--!strict
--[[
Pure-Luau Luau 0.749 register VM with isolated environments, execution budgets, and debug hooks (`Ouro.VM`).
Executes verified bytecode on a block-threaded closure engine with a general host-loop compiler. Falls back lazily to bytecode dispatch only when line, breakpoint, or coverage hooks are active.

```luau
local Ouro = require("./ouro")

local bytecode = assert(Ouro.compile("return math.abs(-42)"))
local env = Ouro.VM.createEnvironment(nil, { libraries = { "base", "math" }, readOnly = true })
assert(env.os == nil and table.isfrozen(env))
local fn = assert(Ouro.VM.loadBytecode(bytecode, { env = env, instructionLimit = 10_000 }))
assert(fn() == 42)
```

[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm)
]]
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeCodec = require("./BytecodeCodec")
local BytecodeDefs = require("./BytecodeDefs")
local RuntimeEnv = require("@self/RuntimeEnv")
local Threaded = require("@self/Threaded")
local Types = require("./Types")
local Verifier = require("@self/Verifier")

local function getDispatchMod(): any
	return Threaded.getDispatch()
end

--- @ignore
type Proto = Types.Proto
--- @ignore
type ProtoModule = Types.ProtoModule
--- @ignore
type LoadOptions = Types.LoadOptions
--- @ignore
type ProtoTemplate = RuntimeEnv.ProtoTemplate

local Tags = BytecodeDefs.Tags
local LBC_CONSTANT_VECTOR, LBC_CONSTANT_VECTORD = Tags.LBC_CONSTANT_VECTOR, Tags.LBC_CONSTANT_VECTORD
local LBC_CONSTANT_TABLE, LBC_CONSTANT_TABLE_WITH_CONSTANTS, LBC_CONSTANT_CLASS_SHAPE =
	Tags.LBC_CONSTANT_TABLE, Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS, Tags.LBC_CONSTANT_CLASS_SHAPE

local protoModuleCache: { [ProtoModule]: { [number]: ProtoTemplate } } = setmetatable({}, { __mode = "k" }) :: any
local formatChunkSrc, validateLoadOptions, argError =
	RuntimeEnv.formatChunkSrc, RuntimeEnv.validateLoadOptions, RuntimeEnv.argError

RuntimeEnv.registerCallerErrorSource()

local function isPlainFrozen(t: any): boolean
	return type(t) == "table" and getmetatable(t) == nil and table.isfrozen(t)
end
local function isDeepFrozenModule(mod: ProtoModule, protos: { Proto }): boolean
	if
		not (
			isPlainFrozen(mod)
			and isPlainFrozen(protos)
			and (mod.strings == nil or isPlainFrozen(mod.strings))
			and (mod.userdataTypes == nil or isPlainFrozen(mod.userdataTypes))
		)
	then
		return false
	end
	for _, p in protos do
		if
			not (
				isPlainFrozen(p)
				and isPlainFrozen(p.code)
				and isPlainFrozen(p.kTypes)
				and isPlainFrozen(p.kValues)
				and isPlainFrozen(p.p)
				and (p.upvalues == nil or isPlainFrozen(p.upvalues))
				and (p.locvars == nil or isPlainFrozen(p.locvars))
			)
		then
			return false
		end
		if p.locvars ~= nil then
			for _, lv in p.locvars do
				if not isPlainFrozen(lv) then
					return false
				end
			end
		end
		for ki, kt in p.kTypes do
			local kv = p.kValues[ki]
			if
				((kt == LBC_CONSTANT_VECTOR or kt == LBC_CONSTANT_VECTORD) and not isPlainFrozen(kv))
				or (kt == LBC_CONSTANT_TABLE and not (isPlainFrozen(kv) and isPlainFrozen(kv.keys)))
				or (kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS and not (isPlainFrozen(kv) and isPlainFrozen(kv.keys) and isPlainFrozen(
					kv.constants
				)))
				or (
					kt == LBC_CONSTANT_CLASS_SHAPE
					and not (isPlainFrozen(kv) and isPlainFrozen(kv.propertyNames) and isPlainFrozen(kv.methodNames))
				)
			then
				return false
			end
		end
	end
	return true
end

local function snapshotMutableProtos(protos: { Proto }): { Proto }
	local out = table.create(#protos) :: { Proto }
	for i, p in protos do
		local kTypes, kv = p.kTypes, table.clone(p.kValues)
		for ki, kt in kTypes do
			local v = kv[ki]
			if type(v) == "table" then
				if (kt == LBC_CONSTANT_VECTOR or kt == LBC_CONSTANT_VECTORD) and not table.isfrozen(v) then
					kv[ki] = table.clone(v)
				elseif kt == LBC_CONSTANT_TABLE or kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS then
					local hasC = kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS and type(v.constants) == "table"
					if
						not table.isfrozen(v)
						or not table.isfrozen(v.keys)
						or (hasC and not table.isfrozen(v.constants))
					then
						local cl = table.clone(v)
						cl.keys, cl.constants =
							table.clone(v.keys), if hasC then table.clone(v.constants) else cl.constants
						kv[ki] = cl
					end
				end
			end
		end
		local cp = table.clone(p :: any)
		cp.code, cp.kTypes, cp.kValues, cp.p = table.clone(p.code), table.clone(kTypes), kv, table.clone(p.p)
		cp.locvars, cp.upvalues =
			if p.locvars then table.clone(p.locvars) else nil, if p.upvalues then table.clone(p.upvalues) else nil
		out[i] = cp
	end
	return out
end

local function loadProtoInternal(
	protoModule: ProtoModule,
	chunkname: string?,
	customEnv: { [any]: any }?,
	loadOpts: LoadOptions?,
	trusted: boolean,
	ephemeral: boolean,
	fromBinary: boolean?
): (((...any) -> ...any)?, string?)
	if type(protoModule) ~= "table" or getmetatable(protoModule :: any) ~= nil then
		return nil, "invalid proto module"
	elseif chunkname ~= nil and type(chunkname) ~= "string" then
		return nil, "invalid chunk name"
	elseif loadOpts ~= nil and type(loadOpts) ~= "table" then
		return nil, "invalid load options"
	elseif customEnv ~= nil and type(customEnv) ~= "table" then
		return nil, "invalid env table"
	elseif protoModule.version == Tags.LBC_VERSION_CLASSES then
		return nil, "unsupported experimental class bytecode (v100)"
	end
	local protos, mainid = protoModule.protos, protoModule.mainid
	if type(protos) ~= "table" or getmetatable(protos :: any) ~= nil or #protos == 0 then
		return nil, "invalid protos table"
	elseif type(mainid) ~= "number" or mainid ~= math.floor(mainid) or mainid < 0 or mainid >= #protos then
		return nil, "invalid main proto id"
	end
	local mainProto = protos[mainid + 1]
	if not mainProto then
		return nil, "invalid main proto id"
	end
	local mainTmpl: ProtoTemplate? = nil
	local cached = if not ephemeral then protoModuleCache[protoModule] else nil
	local templates: { [number]: ProtoTemplate }
	if cached ~= nil then
		templates = cached
	elseif ephemeral and fromBinary then
		if mainProto.nups ~= 0 then
			return nil, "main proto cannot have upvalues"
		end
		templates = {}
		local tmpl, verifyErr = Verifier.verifyAndPredecodeProto(mainProto, protos, true)
		if not tmpl then
			return nil, verifyErr
		end
		mainTmpl, templates[mainProto.id + 1] = tmpl, tmpl
		for i = 1, #protos do
			local p = protos[i]
			if p ~= mainProto then
				local pErr = Verifier.verifyProtoBody(p, protos, true)
				if pErr then
					return nil, pErr
				end
			end
		end
	else
		local verifyErr = Verifier.verifyModule(protoModule, trusted, fromBinary)
		if verifyErr then
			return nil, verifyErr
		end
		templates = {}
		if not ephemeral and isDeepFrozenModule(protoModule, protos) then
			protoModuleCache[protoModule] = templates
		else
			if not trusted and not fromBinary then
				protos = snapshotMutableProtos(protos)
				mainProto = protos[mainid + 1]
			end
			if not ephemeral then
				for i = 1, #protos do
					local p = protos[i]
					templates[p.id + 1] = Verifier.predecodeProtoTemplate(p)
				end
			end
		end
	end

	local env: { [any]: any }, safeRootsMask: number, needsHostWrappers: boolean
	if customEnv ~= nil then
		env, safeRootsMask = customEnv, RuntimeEnv.computeSafeRootsMask(customEnv, loadOpts)
		needsHostWrappers = RuntimeEnv.envNeedsHostWrappers(customEnv)
			or (loadOpts ~= nil and loadOpts.getGlobal ~= nil)
	else
		local rawRl = if loadOpts ~= nil then loadOpts.resourceLimits else nil
		env = RuntimeEnv.createEnvironment(
			nil,
			if rawRl ~= nil and (rawRl :: any) ~= false then { resourceLimits = rawRl :: Types.ResourceLimits } else nil
		)
		safeRootsMask, needsHostWrappers =
			RuntimeEnv.computeDefaultSafeRootsMask(loadOpts), loadOpts ~= nil and loadOpts.getGlobal ~= nil
	end
	local ctx = RuntimeEnv.createModuleContext(
		protos,
		templates,
		formatChunkSrc(chunkname or "=chunk"),
		env,
		safeRootsMask,
		needsHostWrappers,
		loadOpts,
		true
	)
	local mainIdx = mainProto.id + 1
	mainTmpl = mainTmpl or templates[mainIdx] or Verifier.predecodeProtoTemplate(mainProto)
	templates[mainIdx] = mainTmpl :: ProtoTemplate
	ctx.predecoded[mainIdx] =
		Verifier.instantiatePredecoded(mainTmpl :: ProtoTemplate, mainProto, env, ctx.safeRootsMask)
	if Threaded.shouldUseBytecode(ctx) then
		local disp = getDispatchMod()
		return disp.instantiateClosure(ctx, mainProto, disp.EMPTY_UPVALS, env), nil
	end
	return Threaded.instantiateClosure(ctx, mainProto, Threaded.EMPTY_UPVALS, env), nil
end

local function pcallLoadProto(
	pm: ProtoModule,
	name: string?,
	opts: LoadOptions?,
	trusted: boolean,
	ephemeral: boolean,
	fromBinary: boolean?
): (((...any) -> ...any)?, string?)
	local env = if opts then opts.env else nil
	local ok, res, err = pcall(loadProtoInternal, pm, name, env, opts, trusted, ephemeral, fromBinary)
	return if ok then res else nil, if ok then err else tostring(res)
end
local function loadProto(protoModule: ProtoModule, options: LoadOptions?): (((...any) -> ...any)?, string?)
	validateLoadOptions(options, 3)
	if type(protoModule) ~= "table" then
		argError("bad argument #1 to 'loadProto' (ProtoModule table expected, got " .. type(protoModule) .. ")", 2)
	end
	return pcallLoadProto(protoModule, if options then options.name else nil, options, false, false, false)
end
local function loadBytecodeInternal(
	bytecode: string | buffer,
	options: LoadOptions?,
	defaultName: string?
): (((...any) -> ...any)?, string?)
	local isBuf = type(bytecode) == "buffer"
	local len = if isBuf then buffer.len(bytecode :: buffer) else #(bytecode :: string)
	if len == 0 then
		return nil, "empty bytecode"
	elseif (if isBuf then buffer.readu8(bytecode :: buffer, 0) else string.byte(bytecode :: string, 1)) == 0 then
		return nil,
			if isBuf then buffer.readstring(bytecode :: buffer, 1, len - 1) else string.sub(bytecode :: string, 2)
	end
	local decoder = if options then options.decoder else nil
	local protoMod, deserErr = BytecodeCodec.deserializeMutable(bytecode, decoder)
	if not protoMod then
		return nil, deserErr or "invalid bytecode"
	end
	return pcallLoadProto(
		protoMod,
		(if options then options.name else nil) or defaultName,
		options,
		false,
		true,
		decoder == nil
	)
end
local function loadBytecode(bytecode: string | buffer, options: LoadOptions?): (((...any) -> ...any)?, string?)
	validateLoadOptions(options, 3)
	local chunkType = type(bytecode)
	if chunkType ~= "buffer" and chunkType ~= "string" then
		argError("bad argument #1 to 'loadBytecode' (string or buffer expected, got " .. chunkType .. ")", 2)
	end
	return loadBytecodeInternal(bytecode, options, nil)
end
local lazyCompiler: any = nil
local function getCompiler(): any?
	if lazyCompiler == nil then
		local requireFn: any = require
		local ok, mod = pcall(requireFn, "./Compiler")
		if ok and mod ~= nil then
			lazyCompiler = mod
		end
	end
	return lazyCompiler
end
local function formatCompileError(chunkname: string?, source: string, err: string?): string
	local msg, src = err or "compile error", formatChunkSrc(chunkname or source)
	return if string.sub(msg, 1, 1) == ":" then src .. msg else src .. ": " .. msg
end
local function isParseResult(v: any): boolean
	return type(v) == "table" and type(v.arena) == "table" and type(v.root) == "number" and type(v.source) == "string"
end
local function loadValidated(chunk: Types.ChunkInput, options: LoadOptions?): (((...any) -> ...any)?, string?)
	local chunkname, mode, chunkType =
		if options then options.name else nil, if options then options.mode else nil, type(chunk)
	local isPr = chunkType == "table" and isParseResult(chunk)
	if chunkType == "table" and not isPr then
		if mode == "text" then
			argError("ProtoModule cannot be loaded in text mode", 3)
		end
		return pcallLoadProto(chunk :: ProtoModule, chunkname, options, false, false, false)
	elseif chunkType == "buffer" then
		if mode == "text" then
			argError("buffer cannot be loaded in text mode", 3)
		end
		return loadBytecodeInternal(chunk :: buffer, options, nil)
	elseif not isPr and chunkType ~= "string" then
		argError(
			"bad argument #1 to 'load' (expected source string, bytecode buffer, ProtoModule, or ParseResult, got "
				.. chunkType
				.. ")",
			3
		)
	end
	if isPr then
		if mode == "binary" then
			argError("ParseResult cannot be loaded in binary mode", 3)
		end
		local pr = chunk :: Types.ParseResult
		local compiler = getCompiler()
		if not compiler then
			return nil, "Compiler module is not available in standalone VM mode; pass precompiled bytecode"
		end
		local compileOpts: Types.CompileOptions? = if options then options.compile else nil
		local useEnc = compileOpts ~= nil and compileOpts.encoder ~= nil
		local compiled, err = (if useEnc then compiler.compile else compiler.compileProto)(pr, compileOpts)
		if not compiled then
			return nil, formatCompileError(chunkname, pr.source, err)
		elseif useEnc then
			return loadBytecodeInternal(compiled, options, chunkname or pr.source)
		end
		return pcallLoadProto(compiled, chunkname or pr.source, options, true, true, false)
	end
	local str = chunk :: string
	if mode == "binary" then
		return loadBytecodeInternal(str, options, nil)
	elseif mode == "auto" and #str > 0 then
		local b, b2 = string.byte(str, 1), string.byte(str, 2)
		if
			b == 0
			or b == 3
			or (
				((b >= 4 and b <= Tags.LBC_VERSION_MAX) or b == Tags.LBC_VERSION_CLASSES)
				and b2 ~= nil
				and b2 >= Tags.LBC_TYPE_VERSION_MIN
				and b2 <= Tags.LBC_TYPE_VERSION_MAX
			)
		then
			return loadBytecodeInternal(str, options, nil)
		end
	end
	local compiler = getCompiler()
	if not compiler then
		return nil, "Compiler module is not available in standalone VM mode; pass precompiled bytecode"
	end
	local compileOpts: Types.CompileOptions? = if options then options.compile else nil
	local useEnc = compileOpts ~= nil and compileOpts.encoder ~= nil
	local compiled, err = (if useEnc then compiler.compile else compiler.compileProto)(str, compileOpts)
	if not compiled then
		return nil, formatCompileError(chunkname, str, err)
	elseif useEnc then
		return loadBytecodeInternal(compiled, options, chunkname or str)
	end
	return pcallLoadProto(compiled, chunkname or str, options, true, true, false)
end

local STRICT_LIBS: { string } = (
	table.freeze({ "base", "bit32", "math", "string", "table", "utf8", "vector" }) :: any
) :: { string }
local BALANCED_LIBS: { string } = (
	table.freeze({ "base", "bit32", "buffer", "coroutine", "math", "os", "string", "table", "utf8", "vector" }) :: any
) :: { string }
local PRESETS: { [Types.SandboxPreset]: Types.SandboxPresetConfig } = table.freeze({
	strict = table.freeze({
		libraries = STRICT_LIBS,
		inheritHost = false,
		allowDirectives = false,
		instructionLimit = 250_000,
		callLimit = 64,
		timeout = 0.05,
		maxInstructions = 100_000,
		resourceLimits = table.freeze({
			maxStringLength = 65_536,
			maxTableSize = 4_096,
			maxBufferSize = 65_536,
			maxPatternLength = 128,
			maxPatternSteps = 25_000,
			maxMemoryBytes = 4_194_304,
		}) :: Types.ResourceLimits,
	}) :: Types.SandboxPresetConfig,
	balanced = table.freeze({
		libraries = BALANCED_LIBS,
		inheritHost = false,
		allowDirectives = false,
		instructionLimit = 1_000_000,
		callLimit = 128,
		timeout = 0.5,
		maxInstructions = 500_000,
		resourceLimits = RuntimeEnv.DEFAULT_RESOURCE_LIMITS,
	}) :: Types.SandboxPresetConfig,
	trusted = table.freeze({ inheritHost = false, allowDirectives = true }) :: Types.SandboxPresetConfig,
}) :: any

local cachedSandboxMod: any = nil
local function getSandboxMod(): any
	if cachedSandboxMod == nil then
		local m = require("@self/Sandbox")
		m.init(loadValidated, getCompiler, PRESETS)
		cachedSandboxMod = m
	end
	return cachedSandboxMod
end

local EXACT_ERROR_KINDS: { [string]: Types.ErrorKind } = table.freeze({
	["instruction limit exceeded"] = "budget",
	["call stack overflow"] = "budget",
	["execution timeout exceeded"] = "timeout",
	["memory limit exceeded"] = "memory",
	["string length limit exceeded"] = "memory",
	["table size limit exceeded"] = "memory",
	["buffer size limit exceeded"] = "memory",
	["execution interrupted"] = "interrupt",
	["pattern complexity limit exceeded"] = "pattern",
	["pattern length limit exceeded"] = "pattern",
	["pattern too complex"] = "pattern",
	["parse cancelled"] = "cancelled",
	["Parse cancelled"] = "cancelled",
}) :: any
local SYNTAX_PREFIXES: { string } = table.freeze({
	"Expected ",
	"Unexpected ",
	"Malformed ",
	"Unterminated ",
	"Incomplete ",
})
local SYNTAX_MARKERS: { string } = table.freeze({
	"SyntaxError",
	"Exceeded maximum recursion",
	"Exceeded allowed recursion depth",
	"Exceeded allowed type length",
	"Exceeded maximum error",
	"Reached error limit",
})
local COMPILE_MARKERS: { string } = table.freeze({
	"Exceeded function instruction limit",
	"Exceeded module instruction limit",
	"Exceeded jump distance limit",
	"Exceeded local register limit",
	"Exceeded upvalue limit",
	"Exceeded constant limit",
	"Exceeded function count",
	"Out of local registers",
	"Out of upvalue registers",
	"Out of registers",
	"Exceeded closure limit",
	"Exceeded userdata type limit",
	"empty bytecode",
	"trailing data in bytecode",
	"invalid bytecode",
	"invalid proto module",
	"unsupported bytecode version",
	"bytecode version mismatch",
	"bytecode type version mismatch",
	"unexpected EOF in bytecode",
	"unexpected EOF in string table",
	"malformed proto",
	"invalid opcode",
	"unsupported opcode",
	"invalid varint",
	"invalid instruction",
	"empty proto code",
	"register out of bounds",
	"constant out of bounds",
	"index out of bounds",
	"jump target out of bounds",
	"target out of bounds",
	"target is not",
	"misaligned jump target",
	"does not terminate cleanly",
	"main proto cannot have upvalues",
	"invalid table constant",
	"invalid closure constant",
	"unexpected standalone LOP_CAPTURE",
	"invalid string index",
	"upvalue out of bounds",
	"truncated two-word instruction",
	"truncated multi-word instruction",
	"unsupported experimental class bytecode",
	"break statement must be inside a loop",
	"continue statement must be inside a loop",
	"Break statement must be inside a loop",
	"Continue statement must be inside a loop",
	"Cannot use '...' outside a vararg function",
})

local function hasAnySubstring(s: string, list: { string }): boolean
	for _, needle in list do
		if string.find(s, needle, 1, true) ~= nil then
			return true
		end
	end
	return false
end

local function classifyError(err: unknown): Types.ErrorKind
	if type(err) ~= "string" then
		return "runtime"
	end
	local s = err :: string
	local ps, pe = string.find(s, "^.-:%d+: ")
	if ps ~= nil then
		local prefix = string.sub(s, ps, pe :: number)
		local _, schemeEnd = string.find(prefix, "://", 1, true)
		if schemeEnd == nil or string.find(prefix, "[/%]]", schemeEnd + 1) ~= nil then
			s = string.sub(s, (pe :: number) + 1)
		end
	end
	local exact = EXACT_ERROR_KINDS[s]
	if exact ~= nil then
		return exact :: Types.ErrorKind
	end
	for _, prefix in SYNTAX_PREFIXES do
		if string.sub(s, 1, #prefix) == prefix then
			return "syntax"
		end
	end
	if hasAnySubstring(s, SYNTAX_MARKERS) then
		return "syntax"
	elseif hasAnySubstring(s, COMPILE_MARKERS) then
		return "compile"
	end
	return "runtime"
end

return table.freeze({
	--[[
	Frozen definitions of the built-in sandbox safety presets (`strict`, `balanced`, `trusted`).

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#built-in-safety-presets-ouro-presets)
	]]
	PRESETS = PRESETS :: {
		[Types.SandboxPreset]: Types.SandboxPresetConfig,
		strict: Types.SandboxPresetConfig,
		balanced: Types.SandboxPresetConfig,
		trusted: Types.SandboxPresetConfig,
	},
	--[[
	Baseline resource limits used by the `"balanced"` sandbox preset and available for opt-in `LoadOptions.resourceLimits`.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#execution-guards)
	]]
	DEFAULT_RESOURCE_LIMITS = RuntimeEnv.DEFAULT_RESOURCE_LIMITS,
	--[[
	Executes source, binary bytecode, a `ProtoModule`, or a `ParseResult` inside a fresh safe-by-default sandbox, returning `(ok, ...resultsOrErr)`.
	Throws a caller-framed error if `chunk`, `options`, or host option values are invalid; guest compile and runtime errors return `(false, err)`.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#high-level-execution-ouro-run-ouro-sandbox)
	]]
	run = function(chunk: Types.ChunkInput, options: Types.RunOptions?, ...: any): (boolean, ...any)
		return getSandboxMod().run(chunk, options, ...)
	end,
	--[[
	Evaluates a Luau source expression string inside a fresh safe-by-default sandbox (wrapped as `return <expression>`), returning `(ok, ...resultsOrErr)`.
	Accepts Luau source text only (not binary bytecode); throws a caller-framed error if `expression` is not a string or host options are invalid.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#high-level-execution-ouro-run-ouro-sandbox)
	]]
	eval = function(expression: string, options: Types.EvalOptions?, ...: any): (boolean, ...any)
		return getSandboxMod().eval(expression, options, ...)
	end,
	--[[
	Creates a reusable `Sandbox` policy and isolated environment handle (`:run`, `:eval`, `:load`, `:compile`, `:fork`, `:reset`, `:resetBudgets`, `:resetEnv`, `:get`, `:set`).

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#high-level-execution-ouro-run-ouro-sandbox)
	]]
	sandbox = function(options: Types.SandboxOptions?): Types.Sandbox
		return getSandboxMod().new(options)
	end,
	--[[
	Compiles or deserializes a Luau chunk (source, binary bytecode, `ProtoModule`, or `ParseResult`) into a callable sandboxed VM closure, returning `(fn, nil)` or `(nil, err)`.
	Throws a caller-framed error if `chunk`, `options`, or `mode` combinations are invalid.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#low-level-fast-loading-ouro-load)
	]]
	load = function(chunk: Types.ChunkInput, options: LoadOptions?): (((...any) -> ...any)?, string?)
		validateLoadOptions(options, 3)
		return loadValidated(chunk, options)
	end,
	--[[
	Deserializes binary Luau bytecode (`string` or `buffer`) and loads it into a callable closure without invoking the compiler.

	```luau
	local Ouro = require("./ouro")

	local bytecode = assert(Ouro.compile("return ... + 1"))
	local fn = assert(Ouro.VM.loadBytecode(bytecode))
	assert(fn(41) == 42)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/cookbook/precompiled-bytecode#fast-unguarded-execution-via-vm-loadbytecode)
	]]
	loadBytecode = loadBytecode,
	--[[
	Validates and instantiates a callable closure from an in-memory `ProtoModule`.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#precompiled-loading-coverage-debugging)
	]]
	loadProto = loadProto,
	--[[
	Builds an isolated VM global environment table with pure Luau standard libraries or optional host fallbacks.

	```luau
	local Ouro = require("./ouro")

	local env = Ouro.VM.createEnvironment({ greet = function(n: string) return "hi " .. n end }, { libraries = { "base" } })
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

	local base = Ouro.VM.createEnvironment({ sharedVal = 40 })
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
	Clones a VM closure sharing upvalue references with optional new environment and `LoadOptions` overrides, returning `nil` for non-VM functions.
	Throws a caller-framed error if `newEnv` or `loadOpts` is invalid. When both `newEnv` and `loadOpts.env` are supplied, `newEnv` takes precedence; when `loadOpts.resourceLimits` is omitted, limits from the original context and target environment are tightened element-wise (`math.min`).

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#precompiled-loading-coverage-debugging)
	]]
	cloneFunction = Threaded.cloneFunction :: (
		fn: (...any) -> ...any,
		newEnv: { [any]: any }?,
		loadOpts: LoadOptions?
	) -> ((...any) -> ...any)?,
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
	--[[
	Classifies an error value returned by `Ouro.run`, `Ouro.eval`, `Sandbox:run`, or `Ouro.load` into a structured `ErrorKind`.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/vm#execution-guards)
	]]
	classifyError = classifyError,
})
