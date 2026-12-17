--!strict
-- High-level safe-by-default execution (`Ouro.run`) and reusable `Sandbox` handles (`Ouro.sandbox`).
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local RuntimeEnv = require("./RuntimeEnv")
local Suggest = require("../../Internal/Suggest")
local Types = require("../../Types")

type ProtoModule = Types.ProtoModule
type ParseResult = Types.ParseResult
type ChunkInput = Types.ChunkInput
type CompileOptions = Types.CompileOptions
type LoadMode = Types.LoadMode
type LoadOptions = Types.LoadOptions
type ResourceLimits = Types.ResourceLimits
type SandboxPreset = Types.SandboxPreset
type SandboxPresetConfig = Types.SandboxPresetConfig
type SandboxOptions = Types.SandboxOptions
type SandboxLoadOptions = Types.SandboxLoadOptions
type RunOptions = Types.RunOptions
type Sandbox = Types.Sandbox
type ModuleContext = RuntimeEnv.ModuleContext
type LoadFn = (chunk: ChunkInput, options: LoadOptions?) -> (((...any) -> ...any)?, string?)

RuntimeEnv.registerCallerErrorSource()

local argError, hostPcall, closureMeta = RuntimeEnv.argError, RuntimeEnv.hostPcall, RuntimeEnv.closureMeta
local createEnvironment, forkEnvironment, cloneReadOnlyEnv, createIsolatedMath =
	RuntimeEnv.createEnvironment, RuntimeEnv.sandbox, RuntimeEnv.cloneReadOnlyEnv, RuntimeEnv.createIsolatedMath
local hideEnvKey, unhideEnvKey, cleanVmEnvs = RuntimeEnv.hideEnvKey, RuntimeEnv.unhideEnvKey, RuntimeEnv.cleanVmEnvs
local setFromWords, isFiniteNonNeg = RuntimeEnv.setFromWords, RuntimeEnv.isFiniteNonNeg
local validateCompileOptions, validateResourceLimits, validateLibrariesList =
	RuntimeEnv.validateCompileOptions, RuntimeEnv.validateResourceLimits, RuntimeEnv.validateLibrariesList
local resetModuleContext, invalidateEnvRoot, invalidateEnvAll, markEnvNeedsHostWrappers =
	RuntimeEnv.resetModuleContext,
	RuntimeEnv.invalidateEnvRoot,
	RuntimeEnv.invalidateEnvAll,
	RuntimeEnv.markEnvNeedsHostWrappers

local PRESET_LOOKUP: { [any]: SandboxPresetConfig } = nil :: any
local vmLoadFn: LoadFn = nil :: any
local getCompilerFn: () -> any? = nil :: any

local WEAK_KEY_META = table.freeze({ __mode = "k" })
local VALID_LOAD_MODES = setFromWords("text binary auto")
local COMMON_STR =
	"instructionLimit callLimit timeout interruptInterval interrupt resourceLimits compile allowDirectives getGlobal setGlobal safeEnv onCall onReturn onLine onBreak"
local ENV_STR, LOAD_STR = " preset globals libraries inheritHost readOnly", " name mode decoder"
local VALID_SANDBOX_OPTION_KEYS = setFromWords(COMMON_STR .. ENV_STR)
local VALID_SANDBOX_LOAD_KEYS = setFromWords(COMMON_STR .. LOAD_STR)
local VALID_SANDBOX_EVAL_KEYS = setFromWords(COMMON_STR .. " name")
local VALID_RUN_OPTION_KEYS = setFromWords(COMMON_STR .. ENV_STR .. LOAD_STR)
local VALID_EVAL_OPTION_KEYS = setFromWords(COMMON_STR .. ENV_STR .. " name")
local HOOK_KEYS = setFromWords("interrupt getGlobal setGlobal onCall onReturn onLine onBreak")
local PASSTHROUGH_WORDS = "interruptInterval interrupt getGlobal setGlobal safeEnv onCall onReturn onLine onBreak"
local PRESET_COMPILE_OPTS: { [SandboxPreset]: CompileOptions } = table.freeze({
	strict = table.freeze({ allowDirectives = false, maxInstructions = 100_000 }) :: CompileOptions,
	balanced = table.freeze({ allowDirectives = false, maxInstructions = 500_000 }) :: CompileOptions,
	trusted = table.freeze({ allowDirectives = true }) :: CompileOptions,
}) :: any
local cachedPresetBaseEnvs: { [SandboxPreset]: { [any]: any } } = {}

local function getPresetBaseEnv(preset: SandboxPreset): { [any]: any }
	local env = cachedPresetBaseEnvs[preset]
	if env == nil then
		local cfg = PRESET_LOOKUP[preset]
		env = createEnvironment({
			libraries = cfg.libraries,
			inheritHost = cfg.inheritHost,
			readOnly = true,
			resourceLimits = cfg.resourceLimits,
		})
		cachedPresetBaseEnvs[preset] = env
	end
	return env
end

local function resolveOptLimit(ov: (number | false)?, fb: number?): number?
	return if ov == false then nil elseif ov ~= nil then ov :: number else fb
end
local function mergeTable(base: { [string]: any }?, extra: { [string]: any }?, freeze: boolean): { [string]: any }?
	if base == nil and extra == nil then
		return nil
	end
	local out: { [string]: any } = if base ~= nil then table.clone(base) else {}
	if extra ~= nil then
		for k, v in extra do
			if v ~= nil then
				out[k] = v
			end
		end
	end
	return if freeze then table.freeze(out) else out
end
local function mergeResourceLimits(base: ResourceLimits?, override: (ResourceLimits | false)?): ResourceLimits?
	return if override == false
		then nil
		elseif override == nil then base
		else mergeTable(base :: any, override :: any, true) :: ResourceLimits
end
local function validatePreset(raw: any, errLevel: number): SandboxPreset
	if raw == nil then
		return "balanced"
	elseif type(raw) ~= "string" or PRESET_LOOKUP[raw] == nil then
		argError(
			"unknown sandbox preset: "
				.. tostring(raw)
				.. ' (expected "strict", "balanced", or "trusted")'
				.. Suggest.hint(raw, PRESET_LOOKUP :: any),
			errLevel
		)
	end
	return raw :: SandboxPreset
end
local function isParseResult(v: any): boolean
	return type(v) == "table"
		and type(rawget(v, "arena")) == "table"
		and type(rawget(v, "root")) == "number"
		and type(rawget(v, "source")) == "string"
end
local function validateChunkArg(chunk: any, fnName: string, mode: LoadMode?, errLevel: number)
	local t = type(chunk)
	if t == "table" then
		if isParseResult(chunk) then
			if mode == "binary" then
				argError("ParseResult cannot be loaded in binary mode", errLevel)
			end
		elseif mode == "text" then
			argError("ProtoModule cannot be loaded in text mode", errLevel)
		end
	elseif t == "buffer" then
		if mode == "text" then
			argError("buffer cannot be loaded in text mode", errLevel)
		end
	elseif t ~= "string" then
		argError(
			"bad argument #1 to '"
				.. fnName
				.. "' (expected source string, bytecode buffer, ProtoModule, or ParseResult, got "
				.. t
				.. ")",
			errLevel
		)
	end
end

local function validateCommonPolicyOptions(raw: any, validKeys: { [any]: boolean }, label: string, errLevel: number)
	if raw == nil then
		return
	elseif type(raw) ~= "table" then
		argError("invalid " .. label .. ": expected table", errLevel)
	end
	local nextLevel = if errLevel > 0 then errLevel + 1 else 0
	for k in raw :: { [any]: any } do
		if not validKeys[k] then
			argError("unknown " .. label .. " key: " .. tostring(k) .. Suggest.hint(k, validKeys :: any), errLevel)
		end
	end
	if raw.preset ~= nil then
		validatePreset(raw.preset, nextLevel)
	end
	if raw.name ~= nil and type(raw.name) ~= "string" then
		argError("invalid chunk name: expected string", errLevel)
	elseif raw.mode ~= nil and not VALID_LOAD_MODES[raw.mode] then
		argError("invalid load mode: " .. tostring(raw.mode) .. Suggest.hint(raw.mode, VALID_LOAD_MODES), errLevel)
	elseif
		raw.decoder ~= nil
		and type(raw.decoder) ~= "function"
		and not (type(raw.decoder) == "table" and type(raw.decoder.decode) == "function")
	then
		argError("invalid decoder: expected function or table with decode method", errLevel)
	elseif raw.globals ~= nil and type(raw.globals) ~= "table" then
		argError("invalid globals: expected table", errLevel)
	end
	if raw.libraries ~= nil then
		validateLibrariesList(raw.libraries, nextLevel)
	end
	for k in string.gmatch("inheritHost readOnly allowDirectives safeEnv", "%S+") do
		if raw[k] ~= nil and type(raw[k]) ~= "boolean" then
			argError("invalid " .. k .. ": expected boolean", errLevel)
		end
	end
	for k in HOOK_KEYS do
		if raw[k] ~= nil and raw[k] ~= false and type(raw[k]) ~= "function" then
			argError("invalid " .. k .. ": expected function or false", errLevel)
		end
	end
	for k in string.gmatch("instructionLimit callLimit timeout", "%S+") do
		if raw[k] ~= nil and raw[k] ~= false and not isFiniteNonNeg(raw[k]) then
			argError("invalid " .. k .. ": expected non-negative finite number or false", errLevel)
		end
	end
	local ii = raw.interruptInterval
	if ii ~= nil and (not isFiniteNonNeg(ii) or ii < 1 or math.floor(ii) ~= ii) then
		argError("invalid interruptInterval: expected positive finite integer", errLevel)
	end
	if raw.compile ~= nil then
		validateCompileOptions(raw.compile, nextLevel)
	end
	if raw.resourceLimits ~= nil and raw.resourceLimits ~= false then
		validateResourceLimits(raw.resourceLimits, nextLevel, "resourceLimits must be a table or false")
	end
end

local function buildEffectiveCompileOptions(
	baseCompile: CompileOptions?,
	overrideCompile: CompileOptions?,
	allowDirectives: boolean,
	defaultMaxInstructions: number?
): CompileOptions
	local out: { [string]: any } = mergeTable(baseCompile :: any, overrideCompile :: any, false) or {}
	out.allowDirectives = allowDirectives
	if out.maxInstructions == nil and defaultMaxInstructions ~= nil then
		out.maxInstructions = defaultMaxInstructions
	end
	return (table.freeze(out) :: unknown) :: CompileOptions
end
local function resolveAllowDirectives(opts: any, fallback: boolean): boolean
	if opts.allowDirectives ~= nil then
		return opts.allowDirectives
	elseif opts.compile ~= nil and opts.compile.allowDirectives ~= nil then
		return opts.compile.allowDirectives
	end
	return fallback
end
local function applyHiddenKeys(env: { [any]: any }, hidden: { [string]: boolean }?, clearWritable: boolean)
	if hidden ~= nil then
		for hk in hidden do
			if clearWritable then
				env[hk] = nil
			end
			hideEnvKey(env, hk)
		end
	end
end
local function copyPassThrough(dst: { [string]: any }, opts: any, base: any)
	for k in string.gmatch(PASSTHROUGH_WORDS, "%S+") do
		local v = if opts ~= nil then opts[k] else nil
		if v == false and HOOK_KEYS[k] then
			dst[k] = nil
		else
			dst[k] = if v ~= nil then v elseif base ~= nil then base[k] else nil
		end
	end
end

type SandboxInternal = {
	preset: SandboxPreset,
	env: { [any]: any },
	readOnly: boolean,
	allowDirectives: boolean,
	_baseEnv: { [any]: any }?,
	_globals: { [string]: any }?,
	_hiddenGlobals: { [string]: boolean }?,
	_libraries: { string }?,
	_inheritHost: boolean,
	_resourceLimits: ResourceLimits?,
	_compile: CompileOptions?,
	_maxInstructions: number?,
	_contexts: { [ModuleContext]: boolean }?,
	_loadOptsTemplate: LoadOptions,
}

local sandboxState: { [any]: SandboxInternal } = setmetatable({}, WEAK_KEY_META :: any) :: any
local SandboxMethods: { [string]: any } = {}
local SandboxMt: { [string]: any } = {
	__metatable = "locked",
	__index = function(selfObj: any, key: any): any
		local method = SandboxMethods[key]
		if method ~= nil then
			return method
		end
		local st = sandboxState[selfObj]
		if st ~= nil and (key == "preset" or key == "env" or key == "readOnly" or key == "allowDirectives") then
			return (st :: any)[key]
		end
		return nil
	end,
	__newindex = function()
		argError("Sandbox handle is read-only", 2)
	end,
}

local function ensureBaseEnv(self: SandboxInternal): { [any]: any }
	local base = self._baseEnv
	if base == nil then
		local cfg = PRESET_LOOKUP[self.preset]
		base = if self._globals == nil
				and self._libraries == cfg.libraries
				and self._inheritHost == cfg.inheritHost
				and self._resourceLimits == cfg.resourceLimits
			then getPresetBaseEnv(self.preset)
			else createEnvironment({
				globals = self._globals,
				libraries = self._libraries,
				inheritHost = self._inheritHost,
				readOnly = true,
				resourceLimits = self._resourceLimits,
			})
		self._baseEnv = base
	end
	return base :: { [any]: any }
end

local function assertSandboxSelf(self: any, methodName: string): SandboxInternal
	local st = if type(self) == "table" then sandboxState[self] else nil
	if st == nil then
		argError("invalid Sandbox receiver for '" .. methodName .. "'", 3)
	end
	return st :: SandboxInternal
end
local function trackContext(sb: SandboxInternal, fn: (...any) -> ...any)
	local meta = closureMeta[fn]
	if meta == nil or (not meta.ctx.hasLimits and meta.ctx.resourceLimits == nil) then
		return
	end
	local contexts = sb._contexts or (setmetatable({}, WEAK_KEY_META :: any) :: any)
	sb._contexts, (contexts :: { [ModuleContext]: boolean })[meta.ctx] = contexts, true
end
function SandboxMethods:get(name: string): any
	local sb = assertSandboxSelf(self, "get")
	if type(name) ~= "string" then
		argError("bad argument #1 to 'Sandbox:get' (string expected, got " .. type(name) .. ")", 2)
	end
	return sb.env[name]
end

function SandboxMethods:set(name: string, value: any)
	local sb = assertSandboxSelf(self, "set")
	if type(name) ~= "string" then
		argError("bad argument #1 to 'Sandbox:set' (string expected, got " .. type(name) .. ")", 2)
	elseif sb.readOnly then
		argError("cannot modify a read-only sandbox", 2)
	end
	local ng: { [string]: any }? = if sb._globals ~= nil then table.clone(sb._globals) else nil
	if value == nil then
		sb.env[name] = nil
		if ng ~= nil then
			ng[name] = nil
			sb._globals = if next(ng) ~= nil then ng else nil
		end
		if
			sb.env[name] ~= nil
			or sb._inheritHost
			or name == "_G"
			or (name == "math" and (sb._libraries == nil or table.find(sb._libraries, "math") ~= nil))
		then
			hideEnvKey(sb.env, name)
			local hidden = if sb._hiddenGlobals ~= nil then table.clone(sb._hiddenGlobals) else {}
			hidden[name], sb._hiddenGlobals = true, hidden
		end
	else
		if sb._hiddenGlobals ~= nil and sb._hiddenGlobals[name] then
			unhideEnvKey(sb.env, name)
			local hidden = table.clone(sb._hiddenGlobals)
			hidden[name] = nil
			sb._hiddenGlobals = if next(hidden) ~= nil then hidden else nil
		end
		sb.env[name] = value
		local vt = type(value)
		if vt == "table" or vt == "function" or vt == "userdata" then
			cleanVmEnvs[sb.env] = nil
			markEnvNeedsHostWrappers(sb.env)
		end
		ng = ng or {}
		(ng :: { [string]: any })[name], sb._globals = value, ng
	end
	sb._baseEnv = nil
	invalidateEnvRoot(nil, sb.env, name)
end

local function resetBudgetsInternal(sb: SandboxInternal)
	if sb._contexts ~= nil then
		for ctx in sb._contexts do
			resetModuleContext(ctx)
		end
	end
end

local deriveEnvFromBase: (
	baseEnv: { [any]: any }?,
	globals: { [string]: any }?,
	extraGlobals: { [string]: any }?,
	hidden: { [string]: boolean }?,
	libraries: { string }?,
	inheritHost: boolean,
	readOnly: boolean,
	resourceLimits: ResourceLimits?
) -> ({ [any]: any }?, { [any]: any })

local function resetEnvInternal(sb: SandboxInternal)
	if sb.readOnly then
		local freshBase, freshEnv = deriveEnvFromBase(
			nil,
			sb._globals,
			nil,
			sb._hiddenGlobals,
			sb._libraries,
			sb._inheritHost,
			true,
			sb._resourceLimits
		)
		sb._baseEnv, sb.env = freshBase, freshEnv
		local tpl = table.clone(sb._loadOptsTemplate :: any)
		tpl.env = freshEnv
		sb._loadOptsTemplate = tpl :: LoadOptions
		return
	end
	local env = sb.env
	table.clear(env)
	if sb._hiddenGlobals == nil or not sb._hiddenGlobals._G then
		env._G = env
	end
	if
		(sb._globals == nil or sb._globals.math == nil)
		and (sb._hiddenGlobals == nil or not sb._hiddenGlobals.math)
		and (sb._libraries == nil or table.find(sb._libraries, "math") ~= nil)
	then
		env.math = createIsolatedMath()
	end
	if sb._globals ~= nil then
		for k, v in sb._globals do
			if sb._hiddenGlobals == nil or not sb._hiddenGlobals[k] then
				env[k] = v
			end
		end
	end
	if sb._hiddenGlobals ~= nil then
		for k in sb._hiddenGlobals do
			hideEnvKey(env, k)
		end
	end
	invalidateEnvAll(nil, env)
end

function SandboxMethods:resetBudgets()
	resetBudgetsInternal(assertSandboxSelf(self, "resetBudgets"))
end

function SandboxMethods:resetEnv()
	resetEnvInternal(assertSandboxSelf(self, "resetEnv"))
end

function SandboxMethods:reset()
	local sb = assertSandboxSelf(self, "reset")
	resetBudgetsInternal(sb)
	resetEnvInternal(sb)
end

function SandboxMethods:compile(source: string | ParseResult, options: CompileOptions?): (string?, string?)
	local sb = assertSandboxSelf(self, "compile")
	if options ~= nil then
		validateCompileOptions(options, 3)
	end
	local compiler = getCompilerFn()
	if not compiler then
		return nil, "Compiler module is not available in standalone VM mode"
	end
	local effAllowDir = if options ~= nil and options.allowDirectives ~= nil
		then options.allowDirectives
		else sb.allowDirectives
	return compiler.compile(
		source,
		buildEffectiveCompileOptions(sb._compile, options, effAllowDir, sb._maxInstructions)
	)
end

local cachedLexerMod: any = nil
local function isEmptyEvalExpression(expr: string): boolean
	if cachedLexerMod == nil then
		local requireFn: any = require
		local ok, mod = pcall(requireFn, "../../Internal/Lexer")
		if ok and mod ~= nil then
			cachedLexerMod = mod
		else
			return string.match(expr, "^%s*$") ~= nil
		end
	end
	local tok = cachedLexerMod.new(expr):next()
	return tok == 0 or tok == 59
end

local function loadWithPolicy(
	sb: SandboxInternal,
	chunk: ChunkInput,
	options: any,
	fnName: string,
	errLevel: number,
	skipValidate: boolean?
): (((...any) -> ...any)?, string?)
	if not skipValidate then
		validateCommonPolicyOptions(options, VALID_SANDBOX_LOAD_KEYS, "sandbox load option", errLevel)
		validateChunkArg(chunk, fnName, if options ~= nil then options.mode else nil, errLevel)
	end
	local tpl = sb._loadOptsTemplate
	local loadOpts: LoadOptions = tpl
	if options ~= nil then
		local effRl = mergeResourceLimits(sb._resourceLimits, options.resourceLimits)
		local built: { [string]: any } = {
			name = options.name,
			mode = options.mode,
			decoder = options.decoder,
			env = sb.env,
			compile = if options.compile ~= nil or options.allowDirectives ~= nil
				then buildEffectiveCompileOptions(
					sb._compile,
					options.compile,
					resolveAllowDirectives(options, sb.allowDirectives),
					sb._maxInstructions
				)
				else tpl.compile,
			instructionLimit = resolveOptLimit(options.instructionLimit, tpl.instructionLimit),
			callLimit = resolveOptLimit(options.callLimit, tpl.callLimit),
			timeout = resolveOptLimit(options.timeout, tpl.timeout),
			resourceLimits = if effRl ~= nil then effRl else false,
		}
		copyPassThrough(built, options, tpl)
		loadOpts = built :: LoadOptions
	end
	local fn, err = vmLoadFn(chunk, loadOpts)
	if fn ~= nil then
		trackContext(sb, fn)
	end
	return fn, err
end

local function runLoaded(fn: ((...any) -> ...any)?, err: string?, ...: any): (boolean, ...any)
	if fn == nil then
		return false, err
	end
	return hostPcall(fn, ...)
end
function SandboxMethods:load(chunk: ChunkInput, options: SandboxLoadOptions?): (((...any) -> ...any)?, string?)
	return loadWithPolicy(assertSandboxSelf(self, "load"), chunk, options, "Sandbox:load", 4)
end
function SandboxMethods:run(chunk: ChunkInput, options: SandboxLoadOptions?, ...: any): (boolean, ...any)
	local fn, err = loadWithPolicy(assertSandboxSelf(self, "run"), chunk, options, "Sandbox:run", 4)
	return runLoaded(fn, err, ...)
end
function SandboxMethods:eval(expression: string, options: Types.SandboxEvalOptions?, ...: any): (boolean, ...any)
	local sb = assertSandboxSelf(self, "eval")
	if type(expression) ~= "string" then
		argError("bad argument #1 to 'Sandbox:eval' (string expected, got " .. type(expression) .. ")", 2)
	end
	if options ~= nil then
		validateCommonPolicyOptions(options, VALID_SANDBOX_EVAL_KEYS, "sandbox eval option", 3)
	end
	local chunkName = if options ~= nil and options.name ~= nil then options.name else "=eval"
	if isEmptyEvalExpression(expression) then
		return false, RuntimeEnv.formatChunkSrc(chunkName) .. ":1: Expected expression, got <eof>"
	end
	local evalOpts: { [string]: any } = if options ~= nil then table.clone(options :: any) else {}
	evalOpts.mode, evalOpts.name = "text", chunkName
	local fn, err = loadWithPolicy(sb, "return " .. expression .. "\n", evalOpts, "Sandbox:eval", 4, true)
	return runLoaded(fn, err, ...)
end

function deriveEnvFromBase(
	baseEnv: { [any]: any }?,
	globals: { [string]: any }?,
	extraGlobals: { [string]: any }?,
	hidden: { [string]: boolean }?,
	libraries: { string }?,
	inheritHost: boolean,
	readOnly: boolean,
	resourceLimits: ResourceLimits?
): ({ [any]: any }?, { [any]: any })
	if baseEnv ~= nil and not readOnly then
		local env = forkEnvironment(baseEnv, extraGlobals)
		applyHiddenKeys(env, hidden, true)
		return if extraGlobals == nil then baseEnv else nil, env
	elseif baseEnv ~= nil and readOnly and not inheritHost then
		return if extraGlobals == nil then baseEnv else nil, cloneReadOnlyEnv(baseEnv, extraGlobals, hidden)
	end
	local freshBase = createEnvironment({
		globals = globals,
		libraries = libraries,
		inheritHost = inheritHost,
		readOnly = true,
		resourceLimits = resourceLimits,
	})
	if readOnly then
		local env = if inheritHost or hidden == nil then freshBase else cloneReadOnlyEnv(freshBase, nil, hidden)
		if inheritHost and hidden ~= nil then
			applyHiddenKeys(env, hidden, false)
			return nil, env
		end
		return freshBase, env
	end
	local env = forkEnvironment(freshBase)
	applyHiddenKeys(env, hidden, true)
	return freshBase, env
end

local function buildSandboxOrLoadOpts(sb: SandboxInternal?, rawOpts: any, wantSandbox: boolean): (any, LoadOptions)
	local ov: any = rawOpts or {}
	local presetChanged = sb ~= nil and ov.preset ~= nil and ov.preset ~= sb.preset
	local preset: SandboxPreset = if sb ~= nil and ov.preset == nil then sb.preset else validatePreset(ov.preset, 3)
	local cfg, useCfg = PRESET_LOOKUP[preset], sb == nil or presetChanged
	local tpl: any = if sb ~= nil then sb._loadOptsTemplate else nil
	local function pick(oVal: any, cVal: any, sVal: any): any
		return if oVal ~= nil then oVal elseif useCfg then cVal else sVal
	end
	local libraries = if ov.libraries ~= nil
		then (if wantSandbox then table.freeze(table.clone(ov.libraries)) else ov.libraries)
		elseif useCfg then cfg.libraries
		else (sb :: SandboxInternal)._libraries
	local inheritHost = pick(ov.inheritHost, cfg.inheritHost, if sb then sb._inheritHost else false)
	local readOnly = if ov.readOnly ~= nil then ov.readOnly elseif sb ~= nil then sb.readOnly else false
	local resourceLimits = mergeResourceLimits(
		if useCfg then cfg.resourceLimits else (sb :: SandboxInternal)._resourceLimits,
		ov.resourceLimits
	)
	local baseCompile: { [string]: any }? = if sb ~= nil then sb._compile :: any else nil
	if
		presetChanged
		and baseCompile ~= nil
		and (baseCompile.maxInstructions ~= nil or baseCompile.allowDirectives ~= nil)
	then
		local stripped = table.clone(baseCompile)
		stripped.maxInstructions = nil
		stripped.allowDirectives = nil
		baseCompile = if next(stripped) ~= nil then table.freeze(stripped) else nil
	end
	local mergedCompile: CompileOptions? = if ov.compile ~= nil
		then mergeTable(baseCompile, ov.compile, true) :: CompileOptions
		else baseCompile :: CompileOptions?
	local mergedGlobals = mergeTable(if sb ~= nil then sb._globals else nil, ov.globals, false)
	local childHidden: { [string]: boolean }? = nil
	if sb ~= nil and sb._hiddenGlobals ~= nil then
		local ch = table.clone(sb._hiddenGlobals)
		if ov.globals ~= nil then
			for k in ov.globals do
				ch[k] = nil
			end
		end
		childHidden = if next(ch) ~= nil then ch else nil
	end
	local reusableBase: { [any]: any }? = if sb ~= nil
		then (if presetChanged
				or ov.libraries ~= nil
				or ov.inheritHost ~= nil
				or ov.resourceLimits ~= nil
			then nil
			else ensureBaseEnv(sb))
		elseif
			ov.libraries == nil
			and inheritHost == cfg.inheritHost
			and resourceLimits == cfg.resourceLimits
		then getPresetBaseEnv(preset)
		else nil
	local baseEnv, env = deriveEnvFromBase(
		reusableBase,
		mergedGlobals,
		ov.globals,
		childHidden,
		libraries,
		inheritHost,
		readOnly,
		resourceLimits
	)
	local allowDirectives =
		resolveAllowDirectives(ov, if useCfg then cfg.allowDirectives else (sb :: SandboxInternal).allowDirectives)
	local maxIns = if useCfg then cfg.maxInstructions else (sb :: SandboxInternal)._maxInstructions
	local compileOpts: CompileOptions = if mergedCompile == nil
			and allowDirectives == cfg.allowDirectives
			and maxIns == cfg.maxInstructions
		then PRESET_COMPILE_OPTS[preset]
		else buildEffectiveCompileOptions(mergedCompile, nil, allowDirectives, maxIns)
	local loadTpl: { [string]: any } = {
		name = if not wantSandbox then ov.name else nil,
		mode = if not wantSandbox then ov.mode else nil,
		decoder = if not wantSandbox then ov.decoder else nil,
		env = env,
		compile = compileOpts,
		instructionLimit = resolveOptLimit(
			ov.instructionLimit,
			if useCfg then cfg.instructionLimit else tpl.instructionLimit
		),
		callLimit = resolveOptLimit(ov.callLimit, if useCfg then cfg.callLimit else tpl.callLimit),
		timeout = resolveOptLimit(ov.timeout, if useCfg then cfg.timeout else tpl.timeout),
		resourceLimits = if resourceLimits ~= nil then resourceLimits else false,
	}
	copyPassThrough(loadTpl, rawOpts, tpl)
	if not wantSandbox then
		return nil, loadTpl :: LoadOptions
	end
	local handle = setmetatable({}, SandboxMt)
	sandboxState[handle] = {
		preset = preset,
		env = env,
		readOnly = readOnly,
		allowDirectives = allowDirectives,
		_baseEnv = baseEnv,
		_globals = mergedGlobals,
		_hiddenGlobals = childHidden,
		_libraries = libraries,
		_inheritHost = inheritHost,
		_resourceLimits = resourceLimits,
		_compile = mergedCompile,
		_maxInstructions = maxIns,
		_loadOptsTemplate = loadTpl :: LoadOptions,
	}
	return handle, loadTpl :: LoadOptions
end

function SandboxMethods:fork(overrides: SandboxOptions?): Sandbox
	local sb = assertSandboxSelf(self, "fork")
	validateCommonPolicyOptions(overrides, VALID_SANDBOX_OPTION_KEYS, "sandbox option", 3)
	return (buildSandboxOrLoadOpts(sb, overrides, true)) :: Sandbox
end
table.freeze(SandboxMethods)
table.freeze(SandboxMt)
local function newSandbox(options: SandboxOptions?): Sandbox
	validateCommonPolicyOptions(options, VALID_SANDBOX_OPTION_KEYS, "sandbox option", 3)
	return (buildSandboxOrLoadOpts(nil, options, true)) :: Sandbox
end
local function run(chunk: ChunkInput, options: RunOptions?, ...: any): (boolean, ...any)
	validateCommonPolicyOptions(options, VALID_RUN_OPTION_KEYS, "run option", 3)
	validateChunkArg(chunk, "run", if options ~= nil then options.mode else nil, 3)
	local _, loadOpts = buildSandboxOrLoadOpts(nil, options, false)
	local fn, err = vmLoadFn(chunk, loadOpts)
	return runLoaded(fn, err, ...)
end
local function eval(expression: string, options: Types.EvalOptions?, ...: any): (boolean, ...any)
	if type(expression) ~= "string" then
		argError("bad argument #1 to 'eval' (string expected, got " .. type(expression) .. ")", 2)
	end
	validateCommonPolicyOptions(options, VALID_EVAL_OPTION_KEYS, "eval option", 3)
	local chunkName = if options ~= nil and options.name ~= nil then options.name else "=eval"
	if isEmptyEvalExpression(expression) then
		return false, RuntimeEnv.formatChunkSrc(chunkName) .. ":1: Expected expression, got <eof>"
	end
	local evalOpts: { [string]: any } = if options ~= nil then table.clone(options :: any) else {}
	evalOpts.mode, evalOpts.name = "text", chunkName
	local _, loadOpts = buildSandboxOrLoadOpts(nil, evalOpts, false)
	local fn, err = vmLoadFn("return " .. expression .. "\n", loadOpts)
	return runLoaded(fn, err, ...)
end

return table.freeze({
	init = function(loadFn: LoadFn, getCompFn: () -> any?, presetsTable: { [SandboxPreset]: SandboxPresetConfig })
		vmLoadFn, getCompilerFn, PRESET_LOOKUP = loadFn, getCompFn, presetsTable :: any
	end,
	new = newSandbox,
	run = run,
	eval = eval,
})
