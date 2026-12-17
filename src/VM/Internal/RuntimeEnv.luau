--!strict
-- Runtime environment, globals isolation, error formatting, and debug inspection for the Luau VM.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeCodec = require("../../Internal/BytecodeCodec")
local BytecodeDefs = require("../../Internal/BytecodeDefs")
local CallerError = require("../../Internal/CallerError")
local HostEnv = require("./HostEnv")
local Suggest = require("../../Internal/Suggest")
local Types = require("../../Types")

type Proto = Types.Proto
type ResourceLimits = Types.ResourceLimits
type LoadOptions = Types.LoadOptions

export type Upval = { any }
type ProtoCodeBase = {
	code: { number },
	ops: { number },
	argA: { number },
	argB: { number },
	argC: { number },
	argD: { number },
	fcRa: { [number]: number }?,
	auxVal: { [number]: any },
	fcInfo: { [number]: any }?,
	kTypes: { number },
	kValues: { any },
	importIndices: { number }?,
	hasOpenTop: boolean,
	needsZero: boolean,
}
export type ProtoTemplate = ProtoCodeBase & { baseKVals: { [number]: any } }
export type PredecodedProto = ProtoCodeBase & { kVals: { [number]: any } }
export type SnapshotFrame = {
	shortSrc: string,
	line: number,
	dname: string?,
	proto: Proto,
	closure: ((...any) -> ...any)?,
	isCFrame: boolean?,
	meta: ClosureMeta?,
}
export type ModuleContext = {
	protos: { Proto },
	templates: { [number]: ProtoTemplate },
	predecoded: { [number]: PredecodedProto },
	threadedProtos: { [number]: any },
	upvalMutableByProto: { [number]: { boolean } }?,
	policyEpoch: number,
	coverage: { [number]: { number } }?,
	env: { [any]: any },
	ownsEnv: boolean,
	envGroup: { [ModuleContext]: boolean }?,
	safeenv: boolean,
	safeRootsMask: number,
	needsHostWrappers: boolean,
	dupClosureCache: { [number]: (...any) -> ...any }?,
	shortSrc: string,
	isGuarded: boolean,
	hasLimits: boolean,
	insnCount: number,
	insnLimit: number?,
	callLimit: number?,
	effectiveCallLimit: number,
	activeCallCount: number,
	activeThreads: { [thread]: number }?,
	timeout: number?,
	startClock: number?,
	interrupt: (() -> boolean?)?,
	interruptInterval: number,
	nextInterrupt: number,
	interrupted: boolean,
	safeEnvOpt: boolean?,
	getGlobal: ((name: string, env: { [any]: any }) -> any)?,
	setGlobal: ((name: string, value: any, env: { [any]: any }) -> ())?,
	hasDebugHooks: boolean,
	hasLineHook: boolean,
	onCall: ((info: Types.DebugFrameInfo) -> ())?,
	onReturn: ((info: Types.DebugFrameInfo) -> ())?,
	onLine: ((line: number, info: Types.DebugFrameInfo) -> ())?,
	onBreak: ((line: number, info: Types.DebugFrameInfo) -> ())?,
	resourceLimits: ResourceLimits?,
	maxStringLength: number?,
	maxTableSize: number?,
	envInitialKeys: number,
	maxMemoryBytes: number?,
	hasWriteLimits: boolean,
	memBytes: number,
	budgetAbortErr: unknown,
	blockStringMethods: boolean,
	resourceLimitWrappers: { [unknown]: unknown }?,
}
export type ClosureMeta = {
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto?,
	tproto: any?,
	upvals: { any },
	upvalMutable: { boolean }?,
	env: { [any]: any },
	closure: ((...any) -> ...any)?,
}
export type ThreadState = {
	thread: thread,
	fStack: { [number]: { [number]: any } },
	fStackCap: { [number]: number },
	fStackSlots: { [number]: number },
	fMeta: { [number]: ClosureMeta },
	fClosure: { [number]: ((...any) -> ...any)? },
	fPc: { [number]: number },
	fRetPc: { [number]: number },
	fCallA: { [number]: number },
	fCallNRes: { [number]: number },
	fTop: { [number]: number },
	fHasOpenUv: { [number]: boolean },
	fNvarargs: { [number]: number },
	fIsPcall: { [number]: boolean },
	fIsCFrame: { [number]: boolean },
	fVarargs: { [number]: { [number]: any } },
	fVarargsBuf: { [number]: { [number]: any }? },
	fVarargsCap: { [number]: number },
	fOpenUvRegs: { [number]: { number }? },
	fOpenUvObjs: { [number]: { Upval }? },
	fOpenUvCount: { [number]: number },
	fLastLine: { [number]: number },
	fCFunc: { [number]: any },
	fCName: { [number]: (string | boolean)? },
	fSavedPcallDepth: { [number]: number? },
	fSavedXpcallDepth: { [number]: number? },
	fSavedXpcallSnap: { [number]: { SnapshotFrame }? },
	fSavedXpcallIns: { [number]: number? },
	fRetCont: { [number]: any },
	curStack: { [number]: any },
	nextOp: any,
	fastRetVal: any,
	entryDepth: number,
	ic: number,
	thr: number,
	depth: number,
	maxDirtyDepth: number,
	pcallDepth: number,
	activeStackSlots: number,
	entryRetCount: number,
	entryRets: { [number]: unknown },
	threadEnv: { [any]: any }?,
	threadEnvCtx: ModuleContext?,
	threadEnvEnv: { [any]: any }?,
	callLimitHeadroom: number,
	xpcallCaptureDepth: number,
	xpcallSnapshot: { SnapshotFrame }?,
	xpcallSnapshotInsertDepth: number,
	nonYieldableDepth: number,
	hostReentryDepth: number,
}

local typeofFn: (any) -> string = (typeof or type) :: any
local hostError: (any, number?) -> never = error :: any
local hostPcall: (any, ...any) -> (boolean, ...any) = pcall :: any
local hostXpcall: (any, any, ...any) -> (boolean, ...any) = xpcall :: any
local hostDebug: { [string]: any }? = debug :: any
local hostTraceback: ((...any) -> string)? = if hostDebug then hostDebug.traceback else nil
local hostDebugInfo: ((...any) -> ...any)? = if hostDebug then hostDebug.info else nil
local hostGetfenv: ((any?) -> { [any]: any })?, hostSetfenv: ((any, { [any]: any }) -> any)? =
	HostEnv.getfenv, HostEnv.setfenv
local hostGetmetatable: (any) -> any, hostRawget: ({ [any]: any }, any) -> any = getmetatable :: any, rawget :: any
local hostNext: ({ [any]: any }, any?) -> (any, any), hostNewproxy: ((boolean?) -> any)? = next :: any, newproxy :: any
local hostRawset: ({ [any]: any }, any, any) -> { [any]: any } = rawset
local hostTableClear: (({ [any]: any }) -> ())? = if table then table.clear else nil
local hostSetmetatable: ({ [any]: any }, { [any]: any }?) -> { [any]: any } = setmetatable :: any
local hostPairs: (...any) -> ...any = pairs :: any
local hostPairsNext: any = hostPairs({})
local registerCallerErrorSource: () -> () = CallerError.registerSource
local argError: (msg: string, errLevel: number) -> never = CallerError.throw

local WEAK_K, WEAK_KV, EMPTY_OPT_TBL: any =
	table.freeze({ __mode = "k" }), table.freeze({ __mode = "kv" }), table.freeze({})
local function weakK(): any
	return setmetatable({}, WEAK_K :: any)
end
local function weakKV(): any
	return setmetatable({}, WEAK_KV :: any)
end
local function setFromWords(words: string): { [any]: boolean }
	local t: { [any]: boolean } = {}
	for w in string.gmatch(words, "%S+") do
		t[w] = true
	end
	return table.freeze(t) :: any
end

local vmChunkPrefixes: { string } = {}
local function registerVmChunkPrefix(pfx: string)
	if #pfx > 0 and not table.find(vmChunkPrefixes, pfx) then
		vmChunkPrefixes[#vmChunkPrefixes + 1] = pfx
	end
end
local cachedPatternMatch: any = nil
local function getPatternMatch(): any
	if cachedPatternMatch == nil then
		local m = require("./PatternMatch")
		if type(m.chunkPrefix) == "string" then
			registerVmChunkPrefix(m.chunkPrefix)
		end
		cachedPatternMatch = m
	end
	return cachedPatternMatch
end

do
	CallerError.registerSource()
	local _, sample = pcall(function()
		error("@", 1)
	end)
	registerVmChunkPrefix(
		string.match(tostring(sample), "^(.*):%d+: @$") or (if hostDebugInfo then hostDebugInfo(1, "s") else "")
	)
	if hostDebugInfo then
		for _, fn in { BytecodeCodec.deserialize :: any, HostEnv.getHostEnv :: any } do
			local src = hostDebugInfo(fn, "s")
			if type(src) == "string" then
				registerVmChunkPrefix(src)
			end
		end
	end
end

local registeredDirectMetaExtractor: (((...any) -> ...any) -> ClosureMeta?)? = nil
local closureMeta: { [(...any) -> ...any]: ClosureMeta } = weakKV()
local function getClosureMeta(fn: any): ClosureMeta?
	if type(fn) ~= "function" then
		return nil
	end
	local m = closureMeta[fn]
	if m ~= nil then
		return m
	end
	if registeredDirectMetaExtractor ~= nil then
		local extracted = registeredDirectMetaExtractor(fn)
		if extracted ~= nil then
			closureMeta[fn] = extracted
			return extracted
		end
	end
	return nil
end
local threadStates: { [thread]: ThreadState } = weakKV()
local deadSnapshots: { [thread]: { SnapshotFrame } } = weakK()
local threadParentCtx: { [thread]: ModuleContext } = weakK()
local decodedLazyLines: { [Proto]: { lineinfo: { number }, abslineinfo: { number }, gap: number } } = weakK()
local HOST_FUNC_NAMES: { [any]: string } = weakK()
local roProxyData: {
	[any]: {
		store: { [any]: any },
		overrideKeys: { [any]: boolean },
		mt: any,
		libBacking: { [string]: any }?,
		allowed: { [string]: boolean }?,
	},
} =
	weakKV()
local envContexts: { [any]: { [ModuleContext]: boolean } } = weakKV()
local cleanVmEnvs: { [any]: boolean } = weakK()
local deepFrozenCleanEnvs: { [any]: boolean } = weakK()
local rlWrappedToRaw: { [unknown]: unknown } = weakK()
local vmWrappedFuncs: { [unknown]: boolean } = weakK()
local envBlocksStringMethods: { [unknown]: boolean } = weakK()
local lockedMetaMap: { [any]: { [any]: any } } = weakK()
local proxyMetaMap: { [any]: { [any]: any } } = weakKV()
local isolatedMathTables: { [any]: boolean } = weakK()
local envMetaMap: { [any]: any } = weakKV()
local envBackingTable: { [any]: { [any]: any } } = weakKV()
local filteredHostEnv: { [any]: { backing: { [any]: any }, allowed: { [string]: boolean } } } = weakK()
local envResourceLimits: { [unknown]: ResourceLimits } = weakK()
local cachedForkMt: { [any]: any }, cachedForkMtHideMath: { [any]: any } = weakK(), weakK()
local envHideMath: { [any]: boolean }, cachedFrozenBaseSafeMask: { [any]: number } = weakK(), weakK()
local envHiddenKeys: { [any]: { [any]: boolean } } = weakK()

local registeredUnwindFrames: ((ThreadState, number, thread?) -> ())? = nil
local wrapExtractedValue: (val: any, rlWrappers: { [unknown]: unknown }?) -> any
local invalidateEnvAll: (ctx: ModuleContext?, env: { [any]: any }?) -> ()
local guestDebugInfo: (arg1: any?, arg2: any?, arg3: any?) -> ...any
local vmCoroutine: { [string]: any } = {}

local function getActiveThreadState(co: thread): ThreadState?
	local tstate = threadStates[co]
	if tstate ~= nil and coroutine.status(co) == "dead" then
		if tstate.depth > 0 and registeredUnwindFrames ~= nil then
			registeredUnwindFrames(tstate, 0, co)
		end
		threadStates[co] = nil
		return nil
	end
	return tstate
end
local THREAD_ARRAY_KEYS =
	"fStack fStackCap fStackSlots fMeta fClosure fPc fRetPc fCallA fCallNRes fTop fHasOpenUv fNvarargs fIsPcall fIsCFrame fVarargs fVarargsBuf fVarargsCap fOpenUvRegs fOpenUvObjs fOpenUvCount fLastLine fCFunc fCName fSavedPcallDepth fSavedXpcallDepth fSavedXpcallSnap fSavedXpcallIns fRetCont"
local THREAD_ZERO_KEYS =
	"depth maxDirtyDepth pcallDepth activeStackSlots entryRetCount callLimitHeadroom xpcallCaptureDepth xpcallSnapshotInsertDepth nonYieldableDepth hostReentryDepth entryDepth ic thr"
local function getThreadState(): ThreadState
	local co = coroutine.running()
	local existing = threadStates[co]
	if existing ~= nil then
		return existing
	end
	local created: any = { thread = co, entryRets = {}, curStack = {} }
	for k in string.gmatch(THREAD_ZERO_KEYS, "%S+") do
		created[k] = 0
	end
	for k in string.gmatch(THREAD_ARRAY_KEYS, "%S+") do
		created[k] = {}
	end
	threadStates[co] = created
	return created :: ThreadState
end
@native
local function getDecodedLineInfo(proto: Proto): ({ number }?, { number }?, number)
	local cached = decodedLazyLines[proto]
	if cached == nil and type(proto.lineData) == "string" and type(proto.linegaplog2) == "number" then
		local okLines, linfo, absinfo = pcall(BytecodeCodec.decodeLineInfo, proto)
		if okLines and type(linfo) == "table" and type(absinfo) == "table" then
			cached = { lineinfo = linfo, abslineinfo = absinfo, gap = proto.linegaplog2 }
			decodedLazyLines[proto] = cached
		end
	end
	if cached ~= nil then
		return cached.lineinfo, cached.abslineinfo, cached.gap
	end
	return nil, nil, 0
end
@native
local function getLineForPc(proto: Proto, pc: number): number
	local linfo, absinfo, gap = getDecodedLineInfo(proto)
	if linfo ~= nil and absinfo ~= nil and pc >= 1 and pc <= #linfo then
		return (absinfo[bit32.rshift(pc - 1, gap) + 1] or 0) + (linfo[pc] or 0)
	end
	return 0
end
local instanceMethodCache: { [string]: any }, instanceClassMethodChecked: { [string]: boolean }, instanceMethodCacheCount =
	{}, {}, 0
local function resolveShadowedInstanceMethod(obj: any, methodName: any, cur: any): any
	if
		type(cur) ~= "userdata"
		or type(methodName) ~= "string"
		or typeofFn(cur) ~= "Instance"
		or typeofFn(obj) ~= "Instance"
	then
		return cur
	end
	local okCls, clsRes = pcall(function()
		return obj.ClassName
	end)
	local hostInst = if okCls and type(clsRes) == "string" then HostEnv.getHostEnv().Instance else nil
	if hostInst == nil or not hostInst.new then
		return cur
	end
	local clsKey = (clsRes :: string) .. "\0" .. methodName
	if instanceMethodCache[clsKey] ~= nil or instanceClassMethodChecked[clsKey] then
		return instanceMethodCache[clsKey] or cur
	end
	if instanceMethodCacheCount >= 512 then
		table.clear(instanceMethodCache)
		table.clear(instanceClassMethodChecked)
		instanceMethodCacheCount = 0
	end
	local okNew, tmp = pcall(hostInst.new, clsRes)
	if not okNew or tmp == nil then
		okNew, tmp = pcall(hostInst.new, "Folder")
	end
	if okNew and tmp ~= nil then
		instanceClassMethodChecked[clsKey], instanceMethodCacheCount = true, instanceMethodCacheCount + 1
		local okM, fnM = pcall(function()
			return tmp[methodName]
		end)
		local _okDestroy = pcall(function()
			tmp:Destroy()
		end)
		if okM and type(fnM) == "function" then
			instanceMethodCache[clsKey] = fnM
			return fnM
		end
	end
	return cur
end

local ROOT_BIT_IPAIRS, ROOT_BIT_PCALL, ALL_SAFE_ROOTS = bit32.lshift(1, 19), bit32.lshift(1, 22), 0x7ffffff
local ROOT_BITS: { [string]: number } = {}
local SAFE_INVALIDATION_KEYS: { [any]: boolean } = { _G = true }
local BUILTIN_ROOT_BIT: { [number]: number } = {}
do
	local bit = 1
	for name in
		string.gmatch(
			"assert getmetatable rawequal rawget rawlen rawset select setmetatable tonumber tostring type typeof unpack bit32 buffer math string table vector ipairs next Vector3 pcall xpcall coroutine pairs error",
			"%S+"
		)
	do
		ROOT_BITS[name], SAFE_INVALIDATION_KEYS[name] = bit, true
		bit *= 2
	end
	table.freeze(ROOT_BITS)
	table.freeze(SAFE_INVALIDATION_KEYS)
	local exact: { [string]: number } = {
		LBF_SELECT_VARARG = ROOT_BITS.select,
		LBF_TABLE_UNPACK = bit32.bor(ROOT_BITS.table, ROOT_BITS.unpack),
	}
	for bfid, bname in BytecodeDefs.builtinNames do
		local rb = exact[bname]
		if rb == nil then
			local rest = string.lower(string.sub(bname, 5))
			rb = ROOT_BITS[rest] or ROOT_BITS[string.match(rest, "^([a-z0-9]+)_") or ""] or 0
		end
		BUILTIN_ROOT_BIT[bfid] = rb
	end
	table.freeze(BUILTIN_ROOT_BIT)
end

local SAFE_ROOT_VALUES: { [string]: any } = {}
local vmErrorLastMsg: any, vmErrorLastThread: thread?, vmErrorIsRawLevel0 = nil, nil, false

@native
local function clearErrorState()
	vmErrorLastMsg, vmErrorLastThread, vmErrorIsRawLevel0 = nil, nil, false
end
local function resolveHostFuncName(fn: any): string
	if type(fn) ~= "function" then
		return ""
	end
	local cached = HOST_FUNC_NAMES[fn]
	if cached ~= nil then
		return cached
	end
	local resolved = ""
	if hostDebugInfo then
		local ok, name = pcall(hostDebugInfo, fn, "n")
		if ok and type(name) == "string" then
			resolved = name
		end
	end
	HOST_FUNC_NAMES[fn] = resolved
	return resolved
end
local function makeCProto(name: string?): Proto
	return {
		id = 0,
		maxstacksize = 0,
		numparams = 0,
		nups = 0,
		isvararg = true,
		flags = 0,
		code = {},
		kTypes = {},
		kValues = {},
		p = {},
		linedefined = -1,
		debugname = name,
	}
end
local function truncTowardZero(n: number): number
	return if n < 0 then math.ceil(n) else math.floor(n)
end
local function findNearestLuaFrame(tstate: ThreadState, startIdx: number?): number
	local idx, fIsCFrame, fMeta = startIdx or tstate.depth, tstate.fIsCFrame, tstate.fMeta
	while idx >= 1 do
		if not fIsCFrame[idx] and fMeta[idx] ~= nil then
			return idx
		end
		idx -= 1
	end
	return 0
end
local function getCallerMeta(runningCo: thread): ClosureMeta?
	local cs = getActiveThreadState(runningCo)
	local ci = if cs then findNearestLuaFrame(cs) else 0
	return if cs ~= nil and ci >= 1 then cs.fMeta[ci] else nil
end
local function getActiveModuleContext(): ModuleContext?
	local co = coroutine.running()
	local m = getCallerMeta(co)
	return if m ~= nil then m.ctx else threadParentCtx[co]
end

local onPolicyEpochBump: (() -> ())? = nil
local function bumpPolicyEpoch(ctx: ModuleContext)
	ctx.policyEpoch += 1
	if onPolicyEpochBump ~= nil then
		onPolicyEpochBump()
	end
end

local function isHostTaintType(v: any): boolean
	local t = type(v)
	return t == "table" or t == "function" or t == "userdata"
end

local function markEnvNeedsHostWrappers(env: { [any]: any })
	cleanVmEnvs[env] = nil
	local ctxs = envContexts[env]
	if ctxs ~= nil then
		for c in ctxs do
			if not c.needsHostWrappers then
				c.needsHostWrappers = true
				bumpPolicyEpoch(c)
			end
		end
	end
end

local function markEnvWriteIfTracked(tbl: { [any]: any }, val: unknown, force: boolean?)
	if envContexts[tbl] ~= nil or cleanVmEnvs[tbl] then
		if force or isHostTaintType(val) then
			markEnvNeedsHostWrappers(tbl)
		end
	end
end

local function resolveStackFrameAt(tstate: ThreadState?, deadSnap: { SnapshotFrame }?, level: number): ...any
	if tstate ~= nil then
		local snap = tstate.xpcallSnapshot
		local snapCount = if snap then #snap else 0
		local totalDepth = tstate.depth + snapCount
		if level < 0 or level >= totalDepth then
			return false
		end
		local insertDepth, idx = tstate.xpcallSnapshotInsertDepth, totalDepth - level
		if snap and idx > insertDepth and idx <= insertDepth + snapCount then
			local sf = snap[idx - insertDepth]
			local sfMeta = if not sf.isCFrame and sf.closure ~= nil then closureMeta[sf.closure] else nil
			return true, sf.isCFrame == true, sfMeta, sf.closure, 0, nil, sf.dname, sf.shortSrc, sf.line, sf.proto
		end
		local fi = if snap and idx > insertDepth + snapCount then idx - snapCount else idx
		if fi < 1 or fi > tstate.depth then
			return false
		elseif tstate.fIsCFrame[fi] then
			local cFunc, rawName = tstate.fCFunc[fi], tstate.fCName[fi]
			local cName = if type(rawName) == "string" then rawName else resolveHostFuncName(cFunc)
			return true, true, nil, cFunc, 0, cFunc, cName, "[C]", -1, makeCProto(cName)
		end
		local fMeta = tstate.fMeta[fi]
		if fMeta == nil then
			return false
		end
		local proto, fpc = fMeta.proto, tstate.fPc[fi]
		return true,
			false,
			fMeta,
			tstate.fClosure[fi],
			fpc,
			nil,
			proto.debugname,
			fMeta.ctx.shortSrc,
			getLineForPc(proto, fpc),
			proto
	elseif deadSnap ~= nil then
		local sf = deadSnap[#deadSnap - level]
		if sf == nil then
			return false
		end
		local sfMeta = if sf.isCFrame
			then nil
			else (sf.meta or (if sf.closure ~= nil then closureMeta[sf.closure] else nil))
		return true, sf.isCFrame == true, sfMeta, sf.closure, 0, nil, sf.dname, sf.shortSrc, sf.line, sf.proto
	end
	return false
end

local function isSameSandbox(callerMeta: ClosureMeta?, targetMeta: ClosureMeta?): boolean
	return callerMeta == nil
		or targetMeta == nil
		or callerMeta.ctx == targetMeta.ctx
		or callerMeta.ctx.env == targetMeta.ctx.env
end
local function getCallerThreadEnv(tstate: ThreadState, topMeta: ClosureMeta): { [any]: any }
	local tenv = tstate.threadEnv
	if tenv ~= nil and (tstate.threadEnvCtx == topMeta.ctx or tstate.threadEnvEnv == topMeta.ctx.env) then
		return tenv
	end
	return topMeta.ctx.env
end
local function hasForeignSandboxFrame(
	tstate: ThreadState?,
	deadSnap: { SnapshotFrame }?,
	callerMeta: ClosureMeta,
	maxLevel: number
): boolean
	for checkLvl = 0, maxLevel do
		local found, isCFrame, frameMeta = resolveStackFrameAt(tstate, deadSnap, checkLvl)
		if not found then
			break
		elseif not isCFrame and frameMeta ~= nil and not isSameSandbox(callerMeta, frameMeta) then
			return true
		end
	end
	return false
end
local function applyEnvChange(ctx: ModuleContext, prevEnv: { [any]: any }, newEnv: { [any]: any })
	invalidateEnvAll(ctx, prevEnv)
	invalidateEnvAll(nil, newEnv)
	ctx.needsHostWrappers, ctx.dupClosureCache = true, nil
	bumpPolicyEpoch(ctx)
end
local function accessMetaEnv(meta: ClosureMeta, retOnSet: any, isSet: boolean, newEnv: any): any
	if isSet then
		local prevEnv = meta.env
		meta.env = newEnv
		applyEnvChange(meta.ctx, prevEnv, newEnv)
		return retOnSet
	end
	invalidateEnvAll(meta.ctx, meta.env)
	return meta.env
end

local registeredDirectSnapshot: ((thread) -> { SnapshotFrame }?)? = nil

local function guestEnvAccess(isSet: boolean, target: any, newEnv: any): any
	local fname = if isSet then "setfenv" else "getfenv"
	if isSet and type(newEnv) ~= "table" then
		hostError("bad argument #2 to 'setfenv' (table expected, got " .. typeofFn(newEnv) .. ")", 3)
	end
	local co = coroutine.running()
	local tstate = getActiveThreadState(co)
	local dSnap: { SnapshotFrame }? = nil
	if tstate == nil or tstate.depth < 1 then
		if registeredDirectSnapshot ~= nil then
			dSnap = registeredDirectSnapshot(co)
		end
		if dSnap == nil or #dSnap == 0 then
			local meta = getClosureMeta(target)
			if meta then
				return accessMetaEnv(meta, target, isSet, newEnv)
			end
			hostError(fname .. " can only be called from VM code", 3)
			return nil
		end
		tstate = nil
	end
	local t = if not isSet and target == nil then 1 else target
	if type(t) ~= "number" and type(t) ~= "function" then
		t = tonumber(t) or t
	end
	local topMeta: ClosureMeta? = nil
	if tstate ~= nil then
		local topIdx = findNearestLuaFrame(tstate)
		topMeta = if topIdx >= 1 then tstate.fMeta[topIdx] else nil
	elseif dSnap ~= nil then
		for di = #dSnap, 1, -1 do
			local dm = dSnap[di].meta
			if dm ~= nil then
				topMeta = dm
				break
			end
		end
	end
	local function fallbackCFrame(): any
		if isSet then
			hostError("'setfenv' cannot change environment of given object", 3)
		elseif topMeta then
			local env = if tstate ~= nil then getCallerThreadEnv(tstate, topMeta) else topMeta.ctx.env
			invalidateEnvAll(topMeta.ctx, env)
			return env
		end
		return nil
	end
	if type(t) == "number" then
		local lvl = truncTowardZero(t :: number)
		if lvl == 0 and topMeta then
			local env = if tstate ~= nil then getCallerThreadEnv(tstate, topMeta) else topMeta.ctx.env
			if isSet then
				if tstate ~= nil then
					tstate.threadEnv, tstate.threadEnvCtx, tstate.threadEnvEnv = newEnv, topMeta.ctx, topMeta.ctx.env
				end
				applyEnvChange(topMeta.ctx, env, newEnv)
				return
			end
			invalidateEnvAll(topMeta.ctx, env)
			return env
		elseif lvl ~= 0 then
			if topMeta ~= nil and lvl > 0 and hasForeignSandboxFrame(tstate, dSnap, topMeta, lvl) then
				hostError(
					if isSet
						then "'setfenv' cannot change environment of given object"
						else "bad argument #1 to 'getfenv' (invalid level)",
					3
				)
			end
			local found, isCFrame, meta, closure = resolveStackFrameAt(tstate, dSnap, lvl)
			if found then
				return if not isCFrame and meta ~= nil
					then accessMetaEnv(meta, closure, isSet, newEnv)
					else fallbackCFrame()
			end
		end
		hostError("bad argument #1 to '" .. fname .. "' (invalid level)", 3)
	elseif type(t) == "function" then
		local meta = getClosureMeta(t)
		return if meta and (topMeta == nil or isSameSandbox(topMeta, meta))
			then accessMetaEnv(meta, t, isSet, newEnv)
			else fallbackCFrame()
	end
	hostError("bad argument #1 to '" .. fname .. "' (number or function expected)", 3)
	return nil
end

local function guestGetfenv(target: any?): { [any]: any }
	return guestEnvAccess(false, target, nil)
end
local function guestSetfenv(target: any, newEnv: { [any]: any }): any
	return guestEnvAccess(true, target, newEnv)
end

@native
local function chargeMemory(ctx: ModuleContext, bytes: number)
	if bytes <= 0 then
		return
	end
	local nextMem = ctx.memBytes + bytes
	ctx.memBytes = nextMem
	if ctx.maxMemoryBytes ~= nil and nextMem > ctx.maxMemoryBytes then
		ctx.budgetAbortErr, ctx.interrupted = "memory limit exceeded", true
		hostError("memory limit exceeded", 0)
	end
end
local function checkActiveStringLimit(str: string, ctxOpt: ModuleContext?): string
	local ctx = ctxOpt or getActiveModuleContext()
	if ctx ~= nil then
		if ctx.maxStringLength ~= nil and #str > ctx.maxStringLength then
			hostError("string length limit exceeded", 0)
		end
		if ctx.maxMemoryBytes ~= nil and #str > 0 then
			chargeMemory(ctx, #str)
		end
	end
	return str
end
local function vmError(msg: any, level: number?): ...any
	local lvl = 1
	if level ~= nil then
		local n = if type(level) == "number" then level else tonumber(level)
		if not n then
			hostError("bad argument #2 to 'error' (number expected, got " .. type(level) .. ")", 2)
		end
		lvl = truncTowardZero(n :: number)
	end
	local co, out: any, isRaw = coroutine.running(), msg, true
	if (type(msg) == "string" or type(msg) == "number") and lvl > 0 then
		local tstate, msgStr = getActiveThreadState(co), if type(msg) == "string" then msg :: string else tostring(msg)
		out = msgStr
		if tstate and tstate.depth >= 1 then
			local topIdx = findNearestLuaFrame(tstate)
			local topMeta = if topIdx >= 1 then tstate.fMeta[topIdx] else nil
			local limitCtx = if topMeta ~= nil then topMeta.ctx else nil
			local found, isCFrame, fMeta, _, fPc = false, false, nil :: ClosureMeta?, nil, 0
			if not (topMeta ~= nil and hasForeignSandboxFrame(tstate, nil, topMeta, lvl)) then
				found, isCFrame, fMeta, _, fPc = resolveStackFrameAt(tstate, nil, lvl)
			end
			if found and not isCFrame and fMeta ~= nil then
				local fm = fMeta :: ClosureMeta
				local activeCtx = limitCtx or fm.ctx
				local maxStr, line = activeCtx.maxStringLength, getLineForPc(fm.proto, fPc)
				out = if line > 0 then string.format("%s:%d: %s", fm.ctx.shortSrc, line, msgStr) else msgStr
				if maxStr ~= nil and (#msgStr > maxStr or #out > math.max(maxStr, 128)) then
					hostError("string length limit exceeded", 0)
				elseif activeCtx.maxMemoryBytes ~= nil and #out > 0 then
					chargeMemory(activeCtx, #out)
				end
				isRaw = line <= 0
			elseif limitCtx ~= nil then
				checkActiveStringLimit(msgStr, limitCtx)
			end
		end
	end
	vmErrorLastThread, vmErrorLastMsg, vmErrorIsRawLevel0 = co, out, isRaw
	hostError(out, 0)
end

local function stripVmChunkPrefix(err: any): (any, boolean)
	if type(err) == "string" then
		local errStr: string = err
		for _, pfx in vmChunkPrefixes do
			local pfxLen = #pfx
			if string.sub(errStr, 1, pfxLen + 1) == pfx .. ":" then
				local stripped = string.match(errStr, "^:%d+: (.*)$", pfxLen + 1)
				if stripped then
					return stripped, true
				end
			end
		end
	end
	return err, false
end

local function formatVmError(tstate: ThreadState, depth: number, err: any, keepRawForCaller: boolean?): any
	local co = coroutine.running()
	if vmErrorLastMsg ~= nil and err == vmErrorLastMsg and co == vmErrorLastThread then
		if not (vmErrorIsRawLevel0 and keepRawForCaller) then
			clearErrorState()
		end
		return err
	end
	clearErrorState()
	if type(err) ~= "string" then
		return err
	end
	local errStr: string = err
	local targetIdx = if depth >= 1
			and not tstate.fIsCFrame[depth]
			and tstate.fMeta[depth] ~= nil
		then depth
		else findNearestLuaFrame(tstate)
	local meta = if targetIdx >= 1 then tstate.fMeta[targetIdx] else nil
	if meta == nil or (meta.ctx.interrupted and errStr == meta.ctx.budgetAbortErr) then
		return errStr
	end
	local ctx, line = meta.ctx, getLineForPc(meta.proto, tstate.fPc[targetIdx])
	local stripped, wasStripped = stripVmChunkPrefix(errStr)
	local s, e = string.find(errStr, "^.-:%d+: ")
	local hasPrefix = s ~= nil and string.find(string.sub(errStr, s, e :: number), "://", 1, true) == nil
	local body: string? = if wasStripped
		then (if line <= 0 then nil else stripped :: string)
		elseif line > 0 and not hasPrefix then errStr
		else nil
	if body == nil then
		return if wasStripped then stripped else errStr
	end
	local out = string.format("%s:%d: %s", ctx.shortSrc, line, body)
	if ctx.maxStringLength ~= nil then
		local cap = math.max(ctx.maxStringLength, 128)
		if #out > cap then
			out = string.sub(out, 1, cap)
		end
	end
	return out
end

local function appendTraceEntry(
	parts: { string },
	outLen: number,
	shortSrc: string,
	line: number?,
	dname: string?
): number
	local seg = shortSrc
		.. (if line ~= nil and line > 0 then ":" .. tostring(line) else "")
		.. (if dname and #dname > 0 and dname ~= "(main)" then " function " .. dname else "")
		.. "\n"
	parts[#parts + 1] = seg
	return outLen + #seg
end
local function parseNonNegLevel(raw: any, argIdx: number, fnName: string, expectedMsg: string, errLevel: number): number
	local n = if type(raw) == "number" then raw else tonumber(raw)
	if n == nil then
		hostError(string.format("bad argument #%d to '%s' (%s)", argIdx, fnName, expectedMsg), errLevel)
	end
	local lvl = truncTowardZero(n :: number)
	if not (lvl >= 0) then
		hostError(string.format("bad argument #%d to '%s' (level can't be negative)", argIdx, fnName), errLevel)
	end
	return lvl
end
local function getTargetFrames(targetThread: thread, hasThread: boolean): (ThreadState?, { SnapshotFrame }?, number)
	local tstate = getActiveThreadState(targetThread)
	local liveDepth = if tstate then tstate.depth + (if tstate.xpcallSnapshot then #tstate.xpcallSnapshot else 0) else 0
	if liveDepth > 0 then
		return tstate, nil, liveDepth
	end
	local deadSnap = if hasThread then deadSnapshots[targetThread] else nil
	if deadSnap ~= nil and #deadSnap > 0 then
		return nil, deadSnap, #deadSnap
	end
	if registeredDirectSnapshot ~= nil then
		local dSnap = registeredDirectSnapshot(targetThread)
		if dSnap ~= nil and #dSnap > 0 then
			return nil, dSnap, #dSnap
		end
	end
	return nil, nil, 0
end

local function formatTracebackImpl(allowHost: boolean, a1: any?, a2: any?, a3: any?, errLevel: number?): any
	local throwLevel, hasThread, runningCo = errLevel or 3, type(a1) == "thread", coroutine.running()
	local targetThread: thread = if hasThread then a1 :: thread else runningCo
	local msgArg: any, lvlArg: any, argBase =
		if hasThread then a2 else a1, if hasThread then a3 else a2, if hasThread then 2 else 1
	local msg: string? = nil
	if msgArg ~= nil then
		if type(msgArg) ~= "string" and type(msgArg) ~= "number" then
			hostError(
				string.format("bad argument #%d to 'traceback' (string expected, got %s)", argBase, typeofFn(msgArg)),
				throwLevel
			)
		end
		msg = tostring(msgArg)
	end
	local lvl = if lvlArg ~= nil
		then parseNonNegLevel(
			lvlArg,
			argBase + 1,
			"traceback",
			"number expected, got " .. typeofFn(lvlArg),
			throwLevel + 1
		)
		elseif hasThread and targetThread ~= runningCo then 0
		else 1
	local callerMeta = if not allowHost then getCallerMeta(runningCo) else nil
	local tstate, deadSnap, totalDepth = getTargetFrames(targetThread, hasThread)
	if totalDepth == 0 then
		if allowHost and hostTraceback then
			return if hasThread then hostTraceback(targetThread, msg, lvl) else hostTraceback(msg, lvl)
		end
		local res = if msg ~= nil then msg .. "\n" else ""
		return if not allowHost then checkActiveStringLimit(res, nil) else res
	end
	local parts: { string }, outLen = {}, 0
	if msg ~= nil then
		parts[1], parts[2], outLen = msg, "\n", #msg + 1
	end
	local startLvl = if tstate ~= nil and allowHost and targetThread == runningCo and lvl >= 1 then lvl - 1 else lvl
	local curIdx = if tstate ~= nil then findNearestLuaFrame(tstate) else 0
	local chkCtx = if allowHost
		then nil
		elseif callerMeta ~= nil then callerMeta.ctx
		elseif tstate ~= nil and curIdx >= 1 then tstate.fMeta[curIdx].ctx
		else nil
	local maxStr = if chkCtx ~= nil then chkCtx.maxStringLength else nil
	for frameLvl = if not allowHost and callerMeta ~= nil then 0 else startLvl, totalDepth - 1 do
		local found, isCFrame, frameMeta, _, _, _, dname, shortSrc, line =
			resolveStackFrameAt(tstate, deadSnap, frameLvl)
		if
			not allowHost
			and callerMeta ~= nil
			and found
			and not isCFrame
			and frameMeta ~= nil
			and not isSameSandbox(callerMeta, frameMeta)
		then
			break
		elseif frameLvl >= startLvl and found and not isCFrame and shortSrc ~= nil then
			outLen = appendTraceEntry(parts, outLen, shortSrc, line, dname)
			if maxStr ~= nil and outLen > maxStr then
				hostError("string length limit exceeded", throwLevel)
			end
		end
	end
	local res = table.concat(parts)
	return if not allowHost then checkActiveStringLimit(res, nil) else res
end

local function buildSnapshotFrame(tstate: ThreadState, i: number, includeMeta: boolean?): SnapshotFrame?
	if tstate.fIsCFrame[i] then
		local rawName, cFunc = tstate.fCName[i], tstate.fCFunc[i]
		local cName = if type(rawName) == "string" then rawName else resolveHostFuncName(cFunc)
		return {
			shortSrc = "[C]",
			line = -1,
			dname = cName,
			proto = makeCProto(cName),
			closure = cFunc,
			isCFrame = true,
		}
	elseif tstate.fMeta[i] ~= nil then
		local fm = tstate.fMeta[i]
		return {
			shortSrc = fm.ctx.shortSrc,
			line = getLineForPc(fm.proto, tstate.fPc[i]),
			dname = fm.proto.debugname,
			proto = fm.proto,
			closure = tstate.fClosure[i],
			meta = if includeMeta then fm else nil,
			isCFrame = false,
		}
	end
	return nil
end
local function recordDeadSnapshot(co: thread, tstate: ThreadState)
	if tstate.depth <= 0 then
		return
	end
	local snap: { SnapshotFrame } = {}
	for i = 1, tstate.depth do
		local sf = buildSnapshotFrame(tstate, i, true)
		if sf ~= nil then
			snap[#snap + 1] = sf
		end
	end
	if #snap > 0 then
		deadSnapshots[co] = snap
	end
end
local function guestDebugTraceback(a1: any?, a2: any?, a3: any?): any
	return formatTracebackImpl(false, a1, a2, a3, 3)
end
local DEBUG_OPT_BIT: { [string]: number } = table.freeze({ s = 1, l = 2, n = 4, a = 8, f = 16 }) :: any
local DEBUG_INFO_PROTO, DEBUG_RESUME_PROTO = makeCProto("info"), makeCProto("resume")
local function extractDebugInfo(
	options: string,
	shortSrc: string,
	line: number,
	proto: Proto,
	fn: any,
	errLevel: number
): ...any
	local seen, out: { any }, pos = 0, {}, 0
	for i = 1, #options do
		local c = string.sub(options, i, i)
		local bit = DEBUG_OPT_BIT[c]
		if bit == nil then
			hostError("bad argument to 'info' (invalid option)", errLevel)
		elseif bit32.btest(seen, bit) then
			hostError("bad argument to 'info' (duplicate option)", errLevel)
		end
		seen = bit32.bor(seen, bit)
		if c == "a" then
			out[pos + 1], out[pos + 2], pos = proto.numparams, proto.isvararg, pos + 2
		else
			pos += 1
			local dname = proto.debugname
			out[pos] = if c == "s"
				then shortSrc
				elseif c == "l" then line
				elseif c == "n" then (if dname and #dname > 0 and dname ~= "(main)" then dname else "")
				else fn
		end
	end
	return table.unpack(out, 1, pos)
end

function guestDebugInfo(arg1: any?, arg2: any?, arg3: any?): ...any
	local hasThread, runningCo = type(arg1) == "thread", coroutine.running()
	local targetThread: thread = if hasThread then arg1 :: thread else runningCo
	local target: any, optionsAny: any, targetArgIdx =
		if hasThread then arg2 else arg1, if hasThread then arg3 else arg2, if hasThread then 2 else 1
	local isFn, level = false, 0
	if type(target) == "function" then
		if hasThread then
			hostError("bad argument #2 to 'info' (function or level expected)", 2)
		end
		isFn = true
	else
		level = parseNonNegLevel(target, targetArgIdx, "info", "function or level expected", 3)
	end
	if type(optionsAny) ~= "string" then
		if type(optionsAny) ~= "number" then
			hostError(string.format("bad argument #%d to 'info' (string expected)", targetArgIdx + 1), 2)
		end
		optionsAny = tostring(optionsAny)
	end
	local options, callerMeta = optionsAny :: string, getCallerMeta(runningCo)
	local callerWr = if callerMeta ~= nil then callerMeta.ctx.resourceLimitWrappers else nil
	if isFn then
		local meta = closureMeta[target]
		if meta and (callerMeta == nil or isSameSandbox(callerMeta, meta)) then
			return extractDebugInfo(options, meta.ctx.shortSrc, meta.proto.linedefined or 0, meta.proto, target, 3)
		end
		return extractDebugInfo(
			options,
			"[C]",
			-1,
			makeCProto(if meta ~= nil then "" else resolveHostFuncName(target)),
			target,
			3
		)
	end
	local isForeign = hasThread and targetThread ~= runningCo
	local tstate, deadSnap, totalDepth = getTargetFrames(targetThread, hasThread)
	if totalDepth >= 1 then
		if callerMeta ~= nil then
			if isForeign or deadSnap ~= nil then
				for checkLvl = 0, totalDepth - 1 do
					local _, isCFrame, frameMeta = resolveStackFrameAt(tstate, deadSnap, checkLvl)
					if not isCFrame and frameMeta ~= nil then
						if not isSameSandbox(callerMeta, frameMeta) then
							return
						end
						break
					end
				end
			end
			if hasForeignSandboxFrame(tstate, deadSnap, callerMeta, level) then
				return
			end
		end
		local found, _, _, closure, _, _, _, shortSrc, line, proto = resolveStackFrameAt(tstate, deadSnap, level)
		if found and proto ~= nil and shortSrc ~= nil and line ~= nil then
			return extractDebugInfo(options, shortSrc, line, proto, wrapExtractedValue(closure, callerWr), 3)
		end
		return
	elseif level == 0 then
		if isForeign then
			if callerMeta ~= nil or coroutine.status(targetThread) ~= "normal" then
				return
			end
			return extractDebugInfo(options, "[C]", -1, DEBUG_RESUME_PROTO, vmCoroutine.resume or coroutine.resume, 3)
		end
		return extractDebugInfo(options, "[C]", -1, DEBUG_INFO_PROTO, guestDebugInfo, 3)
	end
	return
end

local vmDebug: { [string]: any } =
	table.freeze({ traceback = guestDebugTraceback, info = guestDebugInfo } :: { [string]: any })

local function invalidatePredecodedRoot(targetCtx: ModuleContext, rb: number)
	targetCtx.safeRootsMask = bit32.band(targetCtx.safeRootsMask, bit32.bnot(rb))
	targetCtx.safeenv = targetCtx.safeRootsMask ~= 0
	for _, pdata in targetCtx.predecoded do
		local impIdx = pdata.importIndices
		if impIdx ~= nil then
			local kValues, kVals = pdata.kValues, pdata.kVals
			for _, ki in impIdx do
				local cnt, id0 = BytecodeCodec.decomposeImportId(kValues[ki])
				if cnt >= 1 and id0 >= 0 then
					local rootKey = kValues[id0 + 1]
					if type(rootKey) == "string" and ROOT_BITS[rootKey] == rb then
						kVals[ki] = nil
					end
				end
			end
		end
		local fcRa, fcInfo = pdata.fcRa, pdata.fcInfo
		if fcRa ~= nil and fcInfo ~= nil then
			for pcKey in fcRa do
				local fc = fcInfo[pcKey]
				if fc ~= nil and bit32.btest(fc.rootBit, rb) then
					fcRa[pcKey] = nil
				end
			end
		end
	end
end

local function invalidateCtxList(ctx: ModuleContext?, env: { [any]: any }?, rb: number?)
	local function apply(c: ModuleContext)
		if rb == nil then
			if c.safeRootsMask ~= 0 or c.safeenv then
				bumpPolicyEpoch(c)
			end
			c.safeRootsMask, c.safeenv = 0, false
		elseif bit32.btest(c.safeRootsMask, rb) then
			invalidatePredecodedRoot(c, rb)
			bumpPolicyEpoch(c)
		end
	end
	if ctx ~= nil then
		apply(ctx)
	end
	local group = if env ~= nil then envContexts[env] else nil
	if group ~= nil then
		for siblingCtx in group do
			apply(siblingCtx)
		end
	end
end

function invalidateEnvAll(ctx: ModuleContext?, env: { [any]: any }?)
	invalidateCtxList(ctx, env, nil)
end
local function invalidateEnvRoot(ctx: ModuleContext?, env: { [any]: any }?, key: any)
	if key == "_G" then
		invalidateCtxList(ctx, env, nil)
	elseif type(key) == "string" and ROOT_BITS[key] ~= nil then
		invalidateCtxList(ctx, env, ROOT_BITS[key])
	end
end
local function registerVmWrapper(fn: any, name: string)
	HOST_FUNC_NAMES[fn], vmWrappedFuncs[fn] = name, true
end
@native
local function getBudgetAbortErr(ctx: ModuleContext): unknown
	if ctx.budgetAbortErr ~= nil then
		return ctx.budgetAbortErr
	elseif ctx.interrupted then
		return "execution interrupted"
	elseif ctx.insnLimit ~= nil and ctx.insnCount > ctx.insnLimit then
		return "instruction limit exceeded"
	elseif ctx.maxMemoryBytes ~= nil and ctx.memBytes > ctx.maxMemoryBytes then
		return "memory limit exceeded"
	elseif ctx.timeout ~= nil then
		local sc: number = ctx.startClock or os.clock()
		ctx.startClock = sc
		if (os.clock() - sc) > ctx.timeout then
			return "execution timeout exceeded"
		end
	end
	return nil
end
local function checkActiveTimeout(ctx: ModuleContext)
	local err = getBudgetAbortErr(ctx)
	if err ~= nil then
		if err == "memory limit exceeded" then
			ctx.budgetAbortErr = err
		end
		hostError(err, 0)
	end
end
local function getActiveRlWrappers(): { [unknown]: unknown }?
	local ctx = getActiveModuleContext()
	return if ctx ~= nil then ctx.resourceLimitWrappers else nil
end

local hostCoroutine: { [string]: any }? = coroutine :: any
if hostCoroutine ~= nil then
	local hCoro: any = hostCoroutine
	for k, v in hostCoroutine do
		vmCoroutine[k] = v
	end
	local function makeSpawner(hostSpawner: (any) -> any, isWrap: boolean): (any) -> any
		return function(fn: any): any
			local ownerCtx = getActiveModuleContext()
			if ownerCtx ~= nil and ownerCtx.maxMemoryBytes ~= nil then
				chargeMemory(ownerCtx, 256)
			end
			if type(fn) == "function" then
				local wrapped = wrapExtractedValue(fn, getActiveRlWrappers())
				if vmWrappedFuncs[wrapped] then
					fn = function(...: any): ...any
						if isWrap and ownerCtx ~= nil then
							threadParentCtx[coroutine.running()] = ownerCtx
						end
						local res = table.pack(hostPcall(wrapped, ...))
						if not res[1] then
							hostError((stripVmChunkPrefix(res[2])), 0)
						end
						return table.unpack(res, 2, res.n)
					end
				elseif isWrap and ownerCtx ~= nil then
					fn = function(...: any): ...any
						threadParentCtx[coroutine.running()] = ownerCtx
						return wrapped(...)
					end
				else
					fn = wrapped
				end
			end
			local res = hostSpawner(fn)
			if not isWrap and ownerCtx ~= nil and type(res) == "thread" then
				threadParentCtx[res] = ownerCtx
			end
			return res
		end
	end
	local hResume: ((...any) -> ...any)?, hClose: ((thread) -> (boolean, any))?, hYield: ((...any) -> ...any)?, hIsY: ((thread?) -> boolean)? =
		hCoro.resume, hCoro.close, hCoro.yield, hCoro.isyieldable
	vmCoroutine.create = hCoro.create and makeSpawner(hCoro.create, false)
	vmCoroutine.wrap = hCoro.wrap and makeSpawner(hCoro.wrap, true)
	if hResume ~= nil then
		vmCoroutine.resume = function(co: thread, ...: any): ...any
			local function chk(ok: boolean, ...: any): ...any
				local callerCtx = if not ok then getActiveModuleContext() else nil
				if callerCtx ~= nil then
					checkActiveTimeout(callerCtx)
				end
				return ok, ...
			end
			return chk(hResume(co, ...))
		end
	end
	if hClose ~= nil then
		vmCoroutine.close = function(co: thread): (boolean, any)
			if type(co) ~= "thread" then
				return hClose(co)
			end
			local st = coroutine.status(co)
			if st == "running" or st == "normal" then
				vmError("cannot close " .. st .. " coroutine", 1)
			end
			local ok, err = hClose(co)
			local tstate = threadStates[co]
			if tstate ~= nil and registeredUnwindFrames ~= nil then
				registeredUnwindFrames(tstate, 0, co)
			end
			threadStates[co], deadSnapshots[co], threadParentCtx[co] = nil, nil, nil
			return ok, err
		end
	end
	if hYield ~= nil then
		vmCoroutine.yield = function(...: any): ...any
			local tstate = getActiveThreadState(coroutine.running())
			if tstate ~= nil and tstate.nonYieldableDepth > 0 then
				hostError("attempt to yield across metamethod/C-call boundary", 2)
			end
			return hYield(...)
		end
	end
	if hIsY ~= nil then
		vmCoroutine.isyieldable = function(coArg: thread?): boolean
			local co = if coArg ~= nil then coArg else coroutine.running()
			local tstate = if type(co) == "thread" then getActiveThreadState(co) else nil
			return not (tstate ~= nil and tstate.nonYieldableDepth > 0) and (hIsY(coArg) :: boolean)
		end
	end
	for k in string.gmatch("create wrap resume", "%S+") do
		if vmCoroutine[k] ~= nil then
			registerVmWrapper(vmCoroutine[k], k)
		end
	end
	for k in string.gmatch("close yield isyieldable", "%S+") do
		if vmCoroutine[k] ~= nil then
			HOST_FUNC_NAMES[vmCoroutine[k]] = k
		end
	end
end
table.freeze(vmCoroutine)

local function checkNotReadOnly(t: any, errLvl: number)
	if type(t) == "table" and roProxyData[t] ~= nil then
		hostError("attempt to modify a readonly table", errLvl)
	end
end
local function wrapMaybe(v: any, wr: { [unknown]: unknown }?): any
	return if v ~= nil and (type(v) == "function" or type(v) == "table") then wrapExtractedValue(v, wr) else v
end

local function vmNewproxy(addMt: any): any
	if hostNewproxy == nil then
		hostError("newproxy is not available", 2)
		return nil
	end
	local ctx = getActiveModuleContext()
	if ctx ~= nil and ctx.maxMemoryBytes ~= nil then
		chargeMemory(ctx, if addMt then 128 else 64)
	end
	local u = hostNewproxy(addMt)
	local mt = getmetatable(u)
	if type(mt) == "table" then
		proxyMetaMap[u] = mt
	end
	return u
end

local function vmRawget(...: any): any
	local tbl, k = ...
	if select("#", ...) < 2 or type(tbl) ~= "table" then
		return (hostRawget :: any)(...)
	end
	local roInfo = roProxyData[tbl]
	if roInfo ~= nil then
		local hidden = envHiddenKeys[tbl]
		if hidden ~= nil and hidden[k] then
			return nil
		end
		return wrapMaybe(hostRawget(roInfo.store, k), getActiveRlWrappers())
	end
	return wrapMaybe(hostRawget(tbl, k), getActiveRlWrappers())
end
local function vmNext(...: any): ...any
	local tbl, k = ...
	if select("#", ...) == 0 or type(tbl) ~= "table" then
		return (hostNext :: any)(...)
	end
	local roInfo = roProxyData[tbl]
	if roInfo ~= nil then
		local hidden = envHiddenKeys[tbl]
		local store = roInfo.store
		local nk, nv = hostNext(store, k)
		while nk ~= nil and hidden ~= nil and hidden[nk] do
			nk, nv = hostNext(store, nk)
		end
		if nk == nil then
			return nil
		end
		local wr = getActiveRlWrappers()
		return wrapMaybe(nk, wr), wrapMaybe(nv, wr)
	end
	local nk, nv = hostNext(tbl, k)
	if nk == nil then
		return nil
	end
	local wr = getActiveRlWrappers()
	return wrapMaybe(nk, wr), wrapMaybe(nv, wr)
end
local function vmGetmetatable(...: any): any
	if select("#", ...) == 0 then
		return (hostGetmetatable :: any)()
	elseif type((...)) == "string" then
		return "The metatable is locked"
	end
	return wrapMaybe((hostGetmetatable :: any)(...), getActiveRlWrappers())
end

local function checkTableSizeForInsert(tbl: { [any]: any }, maxTbl: number, posInt: number?, errLevel: number)
	local arrLen = rawlen(tbl)
	if arrLen >= maxTbl then
		hostError("table size limit exceeded", errLevel)
	end
	local tailKey: any = if arrLen > 0 and hostRawget(tbl, arrLen) ~= nil then arrLen else nil
	local extra, nk = 0, hostNext(tbl, tailKey)
	while nk ~= nil do
		extra += 1
		if arrLen + extra >= maxTbl then
			local total = 0
			for _ in hostNext, tbl do
				total += 1
				if
					total >= maxTbl
					and (not (posInt ~= nil and posInt <= 0 and hostRawget(tbl, posInt) ~= nil) or total > maxTbl)
				then
					hostError("table size limit exceeded", errLevel)
				end
			end
			break
		end
		nk = hostNext(tbl, nk)
	end
end

local function vmRawset(tbl: { [any]: any }, k: any, v: any): { [any]: any }
	if type(tbl) == "table" then
		checkNotReadOnly(tbl, 3)
		local cur = getActiveModuleContext()
		if cur ~= nil and v ~= nil and k ~= nil and k == k and hostRawget(tbl, k) == nil then
			local maxTbl = cur.maxTableSize
			if maxTbl ~= nil then
				if type(k) == "number" and k > maxTbl and math.floor(k) == k then
					hostError("table size limit exceeded", 2)
				end
				local effMax = if tbl == cur.env then maxTbl + cur.envInitialKeys else maxTbl
				checkTableSizeForInsert(tbl, effMax, nil, 2)
			end
			if cur.maxMemoryBytes ~= nil then
				chargeMemory(cur, 32)
			end
		end
		if envContexts[tbl] ~= nil then
			invalidateEnvRoot(nil, tbl, k)
			if isHostTaintType(v) then
				markEnvNeedsHostWrappers(tbl)
			end
		elseif cleanVmEnvs[tbl] and isHostTaintType(v) then
			cleanVmEnvs[tbl] = nil
		end
	end
	return hostRawset(tbl, k, v)
end

local function vmTableClear(tbl: { [any]: any })
	checkNotReadOnly(tbl, 3)
	if type(tbl) == "table" and envContexts[tbl] ~= nil then
		invalidateEnvAll(nil, tbl)
	end
	if hostTableClear ~= nil then
		hostTableClear(tbl)
	end
end
@native
local function recordLockedMetatable(tbl: any, mt: any)
	lockedMetaMap[tbl] = if type(mt) == "table" then mt else nil
end
local function vmSetmetatable(tbl: { [any]: any }, mt: { [any]: any }?): { [any]: any }
	if type(tbl) == "table" and envContexts[tbl] ~= nil then
		invalidateEnvAll(nil, tbl)
	end
	local res = hostSetmetatable(tbl, mt)
	recordLockedMetatable(tbl, mt)
	return res
end

local function vmCollectgarbage(opt: any?): any
	if opt == nil then
		return
	elseif type(opt) ~= "string" and type(opt) ~= "number" then
		hostError("bad argument #1 to 'collectgarbage' (string expected, got " .. typeofFn(opt) .. ")", 2)
	end
	local s = tostring(opt)
	if s == "count" then
		return gcinfo()
	elseif s == "collect" then
		return
	end
	hostError("collectgarbage must be called with 'count' or 'collect'", 2)
	return nil
end
local rngSeedCounter = 0
local rngBaseSeed = bit32.bxor(
	math.floor(os.clock() * 1000000) % 4294967296,
	((if os and os.time then os.time() else 0) * 0x45D9F3B) % 4294967296
)
@native
local function pcgNext(rng: { number }): number
	local oldLo, oldHi = rng[1], rng[2]
	local a0, a1, a2, a3 =
		bit32.band(oldLo, 0xffff), bit32.rshift(oldLo, 16), bit32.band(oldHi, 0xffff), bit32.rshift(oldHi, 16)
	local t0 = a0 * 0x7F2D + 105
	local t1 = a0 * 0x4C95 + a1 * 0x7F2D + math.floor(t0 / 65536)
	local t2 = a0 * 0xF42D + a1 * 0x4C95 + a2 * 0x7F2D + math.floor(t1 / 65536)
	local t3 = (a0 * 0x5851 + a1 * 0xF42D + a2 * 0x4C95 + a3 * 0x7F2D + math.floor(t2 / 65536)) % 65536
	rng[1], rng[2] = (t0 % 65536) + (t1 % 65536) * 65536, (t2 % 65536) + t3 * 65536
	return bit32.rrotate(
		bit32.bxor(bit32.bor(bit32.rshift(oldLo, 27), bit32.lshift(oldHi, 5)), bit32.rshift(oldHi, 13)),
		bit32.rshift(oldHi, 27)
	)
end
@native
local function pcgSeed(rng: { number }, seedLo: number, seedHi: number)
	rng[1], rng[2] = 0, 0
	pcgNext(rng)
	local lo = rng[1] + bit32.band(seedLo, 0xffffffff)
	rng[1], rng[2] =
		lo % 4294967296, (rng[2] + bit32.band(seedHi, 0xffffffff) + math.floor(lo / 4294967296)) % 4294967296
	pcgNext(rng)
end
local function checkMathInt(v: any, argIdx: number, fnName: string): (boolean, number)
	local n = if type(v) == "number" then v else tonumber(v)
	if n == nil then
		hostError(string.format("bad argument #%d to '%s' (number expected, got %s)", argIdx, fnName, typeofFn(v)), 3)
	end
	local num = n :: number
	return if num ~= num or num >= 2147483648 or num < -2147483648 then false else true, truncTowardZero(num)
end

local createIsolatedMath: () -> { [string]: any }
do
	local CLEAN_MATH_TEMPLATE: { [string]: any } = table.clone(math :: any)

	@native
	local function isoRandomImpl(rng: { number }?, ...: any): ({ number }, number)
		local r = rng
		if r == nil then
			rngSeedCounter += 1
			local fresh: { number } = { 0, 0 }
			pcgSeed(
				fresh,
				bit32.bxor(rngBaseSeed, (rngSeedCounter * 0x9E3779B9) % 4294967296),
				bit32.bxor(math.floor(os.clock() * 1000000) % 4294967296, (rngSeedCounter * 0x85EBCA6B) % 4294967296)
			)
			r = fresh
		end
		local rr = r :: { number }
		local argc = select("#", ...)
		if argc == 0 then
			local rl, rh = pcgNext(rr), pcgNext(rr)
			return rr, (rh * 4294967296 + rl) * (2 ^ -64)
		elseif argc == 1 or argc == 2 then
			local lArg, uArg = ...
			local okL, l = true, 1
			if argc == 2 then
				okL, l = checkMathInt(lArg, 1, "random")
			end
			local okU, u = checkMathInt(if argc == 2 then uArg else lArg, argc, "random")
			if not okL or not okU or u < l then
				hostError(string.format("bad argument #%d to 'random' (interval is empty)", argc), 3)
			elseif argc == 2 and u - l >= 4294967295 then
				hostError("bad argument #2 to 'random' (interval is too large)", 3)
			end
			local span = u - l + 1
			local rv = pcgNext(rr)
			if span <= 0x200000 then
				return rr, l + math.floor((span * rv) / 4294967296)
			end
			local hi = span * bit32.rshift(rv, 16) + math.floor((span * bit32.band(rv, 0xffff)) / 65536)
			return rr, l + math.floor(hi / 65536)
		end
		hostError("wrong number of arguments", 3)
		return rr, 0
	end

	local function isoRandomseedImpl(rng: { number }?, seedArg: any): { number }
		local _, seedInt = checkMathInt(seedArg, 1, "randomseed")
		local rr = rng or { 0, 0 }
		pcgSeed(rr, bit32.band(seedInt, 0xffffffff), if seedInt < 0 then 0xffffffff else 0)
		return rr
	end

	createIsolatedMath = function(): { [string]: any }
		local rng: { number }? = nil
		local function isoRandom(...: any): number
			local nextRng, res = isoRandomImpl(rng, ...)
			rng = nextRng
			return res
		end
		local function isoRandomseed(seedArg: any)
			rng = isoRandomseedImpl(rng, seedArg)
		end
		HOST_FUNC_NAMES[isoRandom], HOST_FUNC_NAMES[isoRandomseed] = "random", "randomseed"
		local m: { [string]: any } = table.clone(CLEAN_MATH_TEMPLATE)
		m.random, m.randomseed, isolatedMathTables[m] = isoRandom, isoRandomseed, true
		return table.freeze(m)
	end
end

local function vmPairs(t: any): ...any
	local g, st, init = hostPairs(t)
	return if g == hostNext or g == hostPairsNext then vmNext else g, st, init
end
local vmTableUnpack: (...any) -> ...any
local vmTable: { [string]: any }, HOST_WRAPPERS: { [any]: any } = {}, {}
do
	local hostTableInsert: (...any) -> (), hostTableRemove: (...any) -> any = table.insert :: any, table.remove :: any
	local hostTableMove: (...any) -> { unknown }, hostTableSort: (...any) -> () = table.move :: any, table.sort :: any
	local hostTableUnpack: (...any) -> ...any = (table.unpack or unpack) :: any
	local hostTableForeach: ((any, any) -> any)?, hostTableForeachi: ((any, any) -> any)? =
		(table :: any).foreach, (table :: any).foreachi
	local hostStringGsubRaw: (...any) -> (string, number) = string.gsub :: any

	local function runNonYieldable(fn: (...any) -> any, ...: any): any
		local tstate = getActiveThreadState(coroutine.running())
		if tstate == nil then
			return fn(...)
		end
		tstate.nonYieldableDepth += 1
		local ok, res = hostPcall(fn, ...)
		tstate.nonYieldableDepth -= 1
		if not ok then
			hostError(res, 0)
		end
		return res
	end
	local function makeForeach(indexed: boolean): (any, any) -> any
		local fname = if indexed then "foreachi" else "foreach"
		return function(tbl: any, fn: any): any
			if type(tbl) ~= "table" then
				hostError("bad argument #1 to '" .. fname .. "' (table expected, got " .. type(tbl) .. ")", 2)
			elseif type(fn) ~= "function" then
				hostError("bad argument #2 to '" .. fname .. "' (function expected, got " .. type(fn) .. ")", 2)
			end
			local wr = getActiveRlWrappers()
			local wrappedFn = wrapExtractedValue(fn, wr)
			return runNonYieldable(function(): any
				if indexed then
					for i = 1, rawlen(tbl) do
						local res = wrappedFn(i, wrapMaybe(hostRawget(tbl, i), wr))
						if res ~= nil then
							return res
						end
					end
				else
					for k, v in hostNext, tbl do
						local res = wrappedFn(wrapMaybe(k, wr), wrapMaybe(v, wr))
						if res ~= nil then
							return res
						end
					end
				end
				return nil
			end)
		end
	end
	local function wrapUnpackValues(wr: { [unknown]: unknown }?, ...: any): ...any
		local n = select("#", ...)
		if n <= 1 then
			if n == 0 then
				return
			end
			return wrapMaybe((...), wr)
		end
		local out = table.pack(...)
		for i = 1, n do
			out[i] = wrapMaybe(out[i], wr)
		end
		return hostTableUnpack(out, 1, n)
	end
	vmTableUnpack = function(...: any): ...any
		return wrapUnpackValues(getActiveRlWrappers(), hostTableUnpack(...))
	end
	for k, v in table :: { [string]: any } do
		vmTable[k] = v
	end
	vmTable.clear = hostTableClear and vmTableClear
	vmTable.insert = function(list: any, ...: any)
		checkNotReadOnly(list, 3)
		if type(list) == "table" then
			local argc = select("#", ...)
			local val: unknown = if argc >= 2 then select(2, ...) else (...)
			markEnvWriteIfTracked(list, val, false)
		end
		hostTableInsert(list, ...)
	end
	vmTable.remove = function(list: any, ...: any): any
		checkNotReadOnly(list, 3)
		return wrapMaybe(hostTableRemove(list, ...), getActiveRlWrappers())
	end
	vmTable.move = function(a1: any, f: any, e: any, t: any, a2: any?): { unknown }
		local dst = if a2 ~= nil then a2 else a1
		checkNotReadOnly(dst, 3)
		local res = if a2 ~= nil then hostTableMove(a1, f, e, t, a2) else hostTableMove(a1, f, e, t)
		if type(dst) == "table" then
			markEnvWriteIfTracked(dst, nil, true)
		end
		return res
	end
	vmTable.sort = function(list: any, comp: any?)
		checkNotReadOnly(list, 3)
		if comp == nil then
			hostTableSort(list)
			return
		end
		local wr = getActiveRlWrappers()
		local wc: any = wrapMaybe(comp, wr)
		runNonYieldable(
			hostTableSort :: any,
			list,
			if type(wc) == "function"
				then function(a: any, b: any): any
					return (wc :: any)(wrapMaybe(a, wr), wrapMaybe(b, wr))
				end
				else wc
		)
	end
	vmTable.unpack, vmTable.foreach, vmTable.foreachi =
		vmTableUnpack, hostTableForeach and makeForeach(false), hostTableForeachi and makeForeach(true)
	table.freeze(vmTable)
	local function vmStringGsub(s: any, pat: any, repl: any, ...: any): (string, number)
		repl = wrapMaybe(repl, getActiveRlWrappers())
		if select("#", ...) > 0 then
			return hostStringGsubRaw(s, pat, repl, ...)
		end
		return hostStringGsubRaw(s, pat, repl)
	end
	for k in string.gmatch("clear insert remove move sort unpack foreach foreachi", "%S+") do
		local hf, vf = (table :: any)[k], vmTable[k]
		if hf ~= nil and vf ~= nil then
			HOST_WRAPPERS[hf] = vf
			registerVmWrapper(vf, k)
		end
	end
	for _, b in
		{
			{ hostError, vmError, "error" },
			{ hostGetmetatable, vmGetmetatable, "getmetatable" },
			{ hostNext, vmNext, "next" },
			{ hostPairsNext, vmNext },
			{ hostPairs, vmPairs, "pairs" },
			{ hostRawget, vmRawget, "rawget" },
			{ hostRawset, vmRawset, "rawset" },
			{ hostSetmetatable, vmSetmetatable, "setmetatable" },
			{ unpack, vmTableUnpack },
			{ hostStringGsubRaw, vmStringGsub, "gsub" },
			{ HostEnv.getHostEnv().collectgarbage, vmCollectgarbage, "collectgarbage" },
			{ hostGetfenv, guestGetfenv, "getfenv" },
			{ hostSetfenv, guestSetfenv, "setfenv" },
			{ hostTraceback, guestDebugTraceback, "traceback" },
			{ hostDebugInfo, guestDebugInfo, "info" },
			{ hostDebug, vmDebug },
			{ table, vmTable },
			{ hostNewproxy, vmNewproxy, "newproxy" },
		} :: { { any } }
	do
		if b[1] ~= nil then
			HOST_WRAPPERS[b[1]] = b[2]
			if b[3] ~= nil then
				registerVmWrapper(b[2], b[3])
			end
		end
	end
	if hostCoroutine ~= nil then
		HOST_WRAPPERS[hostCoroutine] = vmCoroutine
		for k in string.gmatch("create wrap resume close yield isyieldable", "%S+") do
			if hostCoroutine[k] ~= nil then
				HOST_WRAPPERS[hostCoroutine[k]] = vmCoroutine[k]
			end
		end
	end
end

@native
function wrapExtractedValue(val: any, rlWrappers: { [unknown]: unknown }?): any
	if val ~= nil then
		local t = type(val)
		if t == "function" or t == "table" then
			val = HOST_WRAPPERS[rlWrappedToRaw[val] or val] or rlWrappedToRaw[val] or val
			if rlWrappers ~= nil then
				val = rlWrappers[val] or val
			end
		end
	end
	return val
end

local registeredXpcall: ((fn: any, errHandler: any, ...any) -> (boolean, ...any))? = nil
local registeredXpcallLoader: (() -> any)? = nil
local function vmXpcallDispatch(fn: any, errHandler: any, ...: any): (boolean, ...any)
	local impl = registeredXpcall
	if impl == nil and registeredXpcallLoader ~= nil then
		registeredXpcallLoader()
		impl = registeredXpcall
	end
	if impl ~= nil then
		return impl(fn, errHandler, ...)
	end
	return hostXpcall(fn, errHandler, ...)
end
if hostXpcall ~= nil then
	HOST_WRAPPERS[hostXpcall] = vmXpcallDispatch
	HOST_FUNC_NAMES[vmXpcallDispatch] = "xpcall"
end
local STD_BASE: { [string]: any } = {
	collectgarbage = vmCollectgarbage,
	error = vmError,
	getfenv = guestGetfenv,
	getmetatable = vmGetmetatable,
	newproxy = if hostNewproxy ~= nil then vmNewproxy else nil,
	next = vmNext,
	pairs = vmPairs,
	rawget = vmRawget,
	rawset = vmRawset,
	setfenv = guestSetfenv,
	setmetatable = vmSetmetatable,
	typeof = typeofFn,
	unpack = vmTableUnpack,
	xpcall = vmXpcallDispatch,
}
do
	local hostEnv = HostEnv.getHostEnv()
	for k in
		string.gmatch("assert gcinfo ipairs pcall print rawequal rawlen select tonumber tostring type _VERSION", "%S+")
	do
		STD_BASE[k] = hostEnv[k]
	end
end
local STD_LIBRARIES: { [string]: { [string]: any } } = {
	base = STD_BASE,
	table = table.freeze({ table = vmTable, unpack = vmTableUnpack } :: { [string]: any }),
	coroutine = table.freeze({ coroutine = vmCoroutine } :: { [string]: any }),
	debug = table.freeze({ debug = vmDebug } :: { [string]: any }),
}
for k in string.gmatch("bit32 buffer math os string utf8 vector", "%S+") do
	STD_LIBRARIES[k] = table.freeze({ [k] = HostEnv.getHostEnv()[k] })
end

local STD_KEY_OWNER: { [any]: string } = { loadstring = "base" }
local pureGlobals: { [string]: any }, hostBackedGlobals: { [string]: any } = {}, {}
for libName, libEntries in STD_LIBRARIES do
	for k, v in libEntries do
		if not (k == "unpack" and libName == "table") then
			STD_KEY_OWNER[k] = libName
			if k ~= "math" then
				pureGlobals[k], hostBackedGlobals[k] = v, v
			end
		end
	end
end
table.freeze(STD_KEY_OWNER)
for rootName in ROOT_BITS do
	SAFE_ROOT_VALUES[rootName] = if rootName == "math"
		then math
		elseif rootName ~= "Vector3" then pureGlobals[rootName]
		else nil
end

local HIDDEN_HOST_GLOBALS = setFromWords("_G script loadstring math")
local HOST_FALLBACK_OVERRIDES: { [any]: any } = {}
for k in
	string.gmatch(
		"collectgarbage getfenv setfenv getmetatable next pairs rawget debug error rawset setmetatable coroutine table unpack",
		"%S+"
	)
do
	HOST_FALLBACK_OVERRIDES[k] = pureGlobals[k]
end
table.freeze(HOST_FALLBACK_OVERRIDES)

local function resolveHostGlobalFallback(k: any): any
	if HIDDEN_HOST_GLOBALS[k] then
		return nil
	elseif k == "xpcall" then
		return vmXpcallDispatch
	elseif k == "newproxy" then
		return if hostNewproxy ~= nil then vmNewproxy else nil
	end
	local ov = HOST_FALLBACK_OVERRIDES[k]
	return if ov ~= nil then ov else HostEnv.getHostEnv()[k]
end
setmetatable(
	hostBackedGlobals,
	table.freeze({
		__index = function(_tbl: unknown, k: unknown): unknown
			return resolveHostGlobalFallback(k)
		end,
	})
)
table.freeze(STD_BASE)
table.freeze(STD_LIBRARIES)
table.freeze(pureGlobals)
table.freeze(hostBackedGlobals)
local PURE_ENV_MT = table.freeze({
	__metatable = "locked",
	__index = pureGlobals,
	__newindex = function(tbl: { [any]: any }, key: any, val: any)
		if key == "_G" or (type(key) == "string" and (ROOT_BITS[key] ~= nil or SAFE_ROOT_VALUES[key] ~= nil)) then
			invalidateEnvRoot(nil, tbl, key)
		end
		if
			type(val) == "userdata"
			or ((type(val) == "function" or type(val) == "table") and HOST_WRAPPERS[val] ~= nil)
		then
			markEnvNeedsHostWrappers(tbl)
		end
		rawset(tbl, key, val)
	end,
})
local HOST_ENV_MT = table.freeze({ __metatable = "locked", __index = hostBackedGlobals })
local function isFiniteNonNeg(v: any): boolean
	return type(v) == "number" and v == v and v >= 0 and v < math.huge
end
local VALID_RESOURCE_LIMIT_KEYS =
	setFromWords("maxStringLength maxTableSize maxBufferSize maxPatternLength maxPatternSteps maxMemoryBytes")
local DEFAULT_RESOURCE_LIMITS: ResourceLimits = table.freeze({
	maxStringLength = 1_048_576,
	maxTableSize = 65_536,
	maxBufferSize = 1_048_576,
	maxPatternLength = 256,
	maxPatternSteps = 100_000,
	maxMemoryBytes = 16_777_216,
}) :: ResourceLimits
local VALID_ENV_OPTION_KEYS = setFromWords("globals inheritHost libraries readOnly resourceLimits")
local VALID_LOAD_OPTION_KEYS = setFromWords(
	"name env compile decoder mode timeout instructionLimit callLimit interruptInterval interrupt getGlobal setGlobal safeEnv resourceLimits onCall onReturn onLine onBreak"
)
local validatedFrozenRl: { [any]: boolean } = weakK()
validatedFrozenRl[DEFAULT_RESOURCE_LIMITS] = true
local function validateResourceLimits(raw: unknown, errLevel: number, allowFalseMsg: string?): ResourceLimits
	if validatedFrozenRl[raw] then
		return raw :: ResourceLimits
	elseif type(raw) ~= "table" then
		argError(allowFalseMsg or "resourceLimits must be a table", errLevel)
	end
	for k, v in raw :: { [any]: any } do
		if not VALID_RESOURCE_LIMIT_KEYS[k] then
			argError(
				"unknown resourceLimits option: " .. tostring(k) .. Suggest.hint(k, VALID_RESOURCE_LIMIT_KEYS),
				errLevel
			)
		elseif not isFiniteNonNeg(v) then
			argError("invalid " .. tostring(k) .. ": expected non-negative finite number", errLevel)
		end
	end
	local out: ResourceLimits = if table.isfrozen(raw :: any)
		then raw :: ResourceLimits
		else table.freeze(table.clone(raw :: any)) :: ResourceLimits
	validatedFrozenRl[out] = true
	return out
end
local function validateLibrariesList(libraries: any, errLevel: number): ({ [string]: any }, { [string]: boolean })
	if type(libraries) ~= "table" then
		argError("invalid libraries: expected array of library names", errLevel)
	end
	local lb: { [string]: any }, al: { [string]: boolean }, libLen, libCount = {}, {}, #(libraries :: { any }), 0
	for idx, libName in libraries :: { [any]: any } do
		if type(idx) ~= "number" or idx < 1 or idx > libLen or math.floor(idx) ~= idx then
			argError("invalid libraries: expected array of library names", errLevel)
		end
		local libTable = STD_LIBRARIES[libName]
		if not libTable then
			argError(
				"unknown standard library: " .. tostring(libName) .. Suggest.hint(libName, STD_LIBRARIES),
				errLevel
			)
		end
		libCount += 1
		al[libName] = true
		for k, v in libTable do
			if k ~= "math" then
				lb[k] = v
			end
		end
	end
	if libCount ~= libLen then
		argError("invalid libraries: expected array of library names", errLevel)
	end
	return lb, al
end

type CachedRlArtifact = {
	wrappers: { [unknown]: unknown },
	sLib: { [string]: unknown }?,
	tLib: { [string]: unknown }?,
	bLib: { [string]: unknown }?,
	uLib: { [string]: unknown }?,
	oLib: { [string]: unknown }?,
}
local cachedRlArtifacts: { [ResourceLimits]: CachedRlArtifact } = weakK()
local cachedResourceLimitsMod: any, rlDeps: any = nil, nil
local function getRlArtifact(rl: ResourceLimits): CachedRlArtifact
	local cached = cachedRlArtifacts[rl]
	if cached ~= nil then
		return cached
	end
	if cachedResourceLimitsMod == nil then
		local m = require("./ResourceLimits")
		if type(m.chunkPrefix) == "string" then
			registerVmChunkPrefix(m.chunkPrefix)
		end
		cachedResourceLimitsMod, rlDeps =
			m, table.freeze({
				checkTableSizeForInsert = checkTableSizeForInsert,
				chargeMemory = chargeMemory,
				checkActiveTimeout = checkActiveTimeout,
				getActiveModuleContext = getActiveModuleContext,
				getActiveThreadState = getActiveThreadState,
				wrapExtractedValue = wrapExtractedValue,
				registerVmWrapper = registerVmWrapper,
				rlWrappedToRaw = rlWrappedToRaw,
				roProxyData = roProxyData,
				vmTable = vmTable,
				vmTableInsert = vmTable.insert,
				vmTableMove = vmTable.move,
				vmStringGsub = HOST_WRAPPERS[string.gsub],
				getPatternMatch = getPatternMatch,
				markEnvWriteIfTracked = markEnvWriteIfTracked,
			})
	end
	local wrappers, sLib, tLib, bLib, uLib, oLib = cachedResourceLimitsMod.build(rl, rlDeps)
	local art: CachedRlArtifact =
		{ wrappers = wrappers, sLib = sLib, tLib = tLib, bLib = bLib, uLib = uLib, oLib = oLib }
	cachedRlArtifacts[rl] = art
	return art
end

@native
local function resolveLiveMetatable(obj: any): { [any]: any }?
	local rawMt = hostGetmetatable(obj)
	if rawMt == nil then
		if lockedMetaMap[obj] ~= nil then
			lockedMetaMap[obj] = nil
		end
		return nil
	end
	local lm = lockedMetaMap[obj]
	if lm ~= nil then
		if lm == rawMt then
			return lm
		end
		local lockVal = hostRawget(lm, "__metatable")
		if lockVal ~= nil and lockVal == rawMt then
			return lm
		end
		lockedMetaMap[obj] = nil
	end
	return if type(rawMt) == "table" then rawMt else nil
end

local function getInternalMetatable(obj: any): { [any]: any }?
	local t = type(obj)
	if t ~= "table" and t ~= "userdata" then
		return nil
	end
	local envMt = envMetaMap[obj]
	if envMt ~= nil then
		return envMt
	end
	local proxyMt = proxyMetaMap[obj]
	if proxyMt ~= nil then
		return proxyMt
	end
	return resolveLiveMetatable(obj)
end
local SAFE_STD_TABLES: { [any]: boolean } = {}
for k, v in STD_LIBRARIES do
	if k ~= "base" and k ~= "math" and v[k] ~= nil then
		SAFE_STD_TABLES[v[k]] = true
	end
end
table.freeze(SAFE_STD_TABLES)
local function scanForHostWrappers(root: { [any]: any }, skipStdAtRoot: boolean): boolean
	local visited: { [any]: boolean }, queue: { { [any]: any } }, head, tail, budget =
		{ [root] = true }, { root }, 1, 1, 64
	local function check(cur: any, x: any, skipStd: boolean): boolean
		local t = type(x)
		if t == "userdata" then
			return true
		elseif t ~= "function" and t ~= "table" then
			return false
		elseif HOST_WRAPPERS[x] ~= nil then
			return true
		elseif
			t == "table"
			and not visited[x]
			and not (skipStd and cur == root and (x == root or isolatedMathTables[x] or SAFE_STD_TABLES[x]))
		then
			visited[x], tail = true, tail + 1
			queue[tail] = x
		end
		return false
	end
	while head <= tail do
		local cur = queue[head]
		head += 1
		if cur ~= root and (getmetatable(cur :: any) ~= nil or getInternalMetatable(cur) ~= nil) then
			return true
		end
		for k, v in hostNext, cur do
			budget -= 1
			if budget < 0 or check(cur, k, false) or check(cur, v, skipStdAtRoot) then
				return true
			end
		end
	end
	return false
end

local function isDeepPlainFrozen(root: { [any]: any }): boolean
	if not table.isfrozen(root) then
		return false
	end
	local visited: { [any]: boolean }, queue: { { [any]: any } }, head, tail, budget =
		{ [root] = true }, { root }, 1, 1, 64
	while head <= tail do
		local cur = queue[head]
		head += 1
		for k, v in hostNext, cur do
			budget -= 1
			if budget < 0 then
				return false
			end
			if type(k) == "table" and not visited[k] and not SAFE_STD_TABLES[k] then
				if not table.isfrozen(k) or getmetatable(k :: any) ~= nil or getInternalMetatable(k) ~= nil then
					return false
				end
				visited[k], tail = true, tail + 1
				queue[tail] = k
			end
			if type(v) == "table" and not visited[v] and not SAFE_STD_TABLES[v] then
				if not table.isfrozen(v) or getmetatable(v :: any) ~= nil or getInternalMetatable(v) ~= nil then
					return false
				end
				visited[v], tail = true, tail + 1
				queue[tail] = v
			end
		end
	end
	return true
end

local function envNeedsHostWrappers(env: any): boolean
	if type(env) ~= "table" or not cleanVmEnvs[env] then
		return true
	elseif deepFrozenCleanEnvs[env] or roProxyData[env] ~= nil then
		return false
	end
	return scanForHostWrappers(env, true)
end
local function lookupFilteredHost(backing: { [any]: any }, allowed: { [string]: boolean }, k: any): any
	local bv = rawget(backing, k)
	if bv ~= nil then
		return bv
	end
	local owner = STD_KEY_OWNER[k]
	return if owner ~= nil and not allowed[owner] then nil else resolveHostGlobalFallback(k)
end
local function attachEnvFlags(env: { [any]: any }, rl: ResourceLimits?, blocksString: boolean, isClean: boolean)
	if rl ~= nil then
		envResourceLimits[env] = rl
	end
	if blocksString then
		envBlocksStringMethods[env] = true
	end
	if isClean then
		cleanVmEnvs[env] = true
	end
end
local function applyRlLibs(
	dst: { [any]: any },
	art: CachedRlArtifact?,
	allowed: { [string]: boolean }?,
	overrideKeys: { [any]: boolean }?
)
	if art == nil then
		return
	end
	local function setKey(k: string, libName: string, v: any)
		if v ~= nil and (allowed == nil or allowed[libName]) then
			dst[k] = v
			if overrideKeys ~= nil then
				overrideKeys[k] = true
			end
		end
	end
	setKey("string", "string", art.sLib)
	setKey("table", "table", art.tLib)
	setKey("buffer", "buffer", art.bLib)
	setKey("utf8", "utf8", art.uLib)
	setKey("os", "os", art.oLib)
	setKey("tostring", "base", art.wrappers[tostring])
end
local function copyOverrides(dst: { [any]: any }, overrides: { [any]: any }?, markKeys: { [any]: boolean }?)
	if overrides ~= nil then
		for k, v in overrides do
			dst[k] = v
			if markKeys ~= nil then
				markKeys[k] = true
			end
		end
	end
end

local function createEnvironment(options: Types.EnvironmentOptions?): { [any]: any }
	if options == nil then
		local env: { [any]: any } = { math = createIsolatedMath() }
		env._G, envMetaMap[env], cleanVmEnvs[env] = env, PURE_ENV_MT, true
		return setmetatable(env, PURE_ENV_MT) :: any
	elseif type(options) ~= "table" then
		argError("environment options must be a table", 2)
	end
	local o: any = options
	for k in options :: { [any]: any } do
		if not VALID_ENV_OPTION_KEYS[k] then
			argError("unknown environment option: " .. tostring(k) .. Suggest.hint(k, VALID_ENV_OPTION_KEYS :: any), 2)
		end
	end
	local overrides = o.globals
	if overrides ~= nil and type(overrides) ~= "table" then
		argError("environment globals must be a table", 2)
	end
	local inheritHost, readOnly, libraries = o.inheritHost == true, o.readOnly == true, o.libraries
	if o.inheritHost ~= nil and type(o.inheritHost) ~= "boolean" then
		argError("environment inheritHost must be a boolean", 2)
	elseif o.readOnly ~= nil and type(o.readOnly) ~= "boolean" then
		argError("environment readOnly must be a boolean", 2)
	elseif libraries ~= nil and type(libraries) ~= "table" then
		argError("environment libraries must be a table", 2)
	end
	local resourceLimits: ResourceLimits? = if o.resourceLimits ~= nil
		then validateResourceLimits(o.resourceLimits, 3)
		else nil
	local rlArt: CachedRlArtifact? = if resourceLimits ~= nil then getRlArtifact(resourceLimits) else nil
	local libBacking: { [string]: any }?, allowed: { [string]: boolean }? = nil, nil
	if libraries ~= nil then
		local lb, al = validateLibrariesList(libraries, 2)
		applyRlLibs(lb, rlArt, al, nil)
		libBacking, allowed = table.freeze(lb), table.freeze(al)
	end
	local blocksString = allowed ~= nil and not (allowed :: { [string]: boolean })["string"]
	local wantIsolatedMath = (allowed == nil or allowed["math"] == true)
		and (overrides == nil or (overrides :: { [any]: any }).math == nil)
	local cleanOv = overrides == nil or not scanForHostWrappers(overrides, false)
	local isRoProxy = readOnly and inheritHost
	local env: { [any]: any } = if isRoProxy or not readOnly then {} else table.clone(libBacking or pureGlobals)
	local overrideKeys: { [any]: boolean }? = if isRoProxy then { _G = true, script = true, loadstring = true } else nil
	if isRoProxy or libBacking == nil then
		applyRlLibs(env, rlArt, allowed, overrideKeys)
	end
	if wantIsolatedMath then
		env.math = createIsolatedMath()
		if overrideKeys ~= nil then
			overrideKeys.math = true
		end
	end
	if isRoProxy then
		local proxy: { [any]: any } = {}
		copyOverrides(env, overrides, overrideKeys)
		if overrides == nil or (overrides :: { [any]: any })._G == nil then
			env._G = proxy
			local okMap = overrideKeys :: { [any]: boolean }
			okMap._G = true
		end
		local roInfo = {
			store = table.freeze(env),
			overrideKeys = table.freeze(overrideKeys :: { [any]: boolean }),
			mt = nil :: any,
			libBacking = libBacking,
			allowed = allowed,
		}
		local mt: { [string]: any } = {
			__index = function(selfObj: any, k: any): any
				local hidden = envHiddenKeys[selfObj]
				if hidden ~= nil and hidden[k] then
					return nil
				elseif roInfo.overrideKeys[k] then
					return roInfo.store[k]
				elseif roInfo.libBacking ~= nil and roInfo.allowed ~= nil then
					return lookupFilteredHost(roInfo.libBacking, roInfo.allowed, k)
				end
				return hostBackedGlobals[k]
			end,
			__newindex = function()
				hostError("attempt to modify a readonly table", 2)
			end,
		}
		roInfo.mt = mt
		roProxyData[proxy], envMetaMap[proxy] = table.freeze(roInfo) :: any, mt
		if libBacking ~= nil and allowed ~= nil then
			filteredHostEnv[mt] = table.freeze({ backing = libBacking, allowed = allowed }) :: any
		end
		attachEnvFlags(proxy, resourceLimits, blocksString, false)
		table.freeze(setmetatable(proxy, mt))
		mt.__metatable = "locked"
		table.freeze(mt)
		return proxy :: any
	end
	env._G = env
	copyOverrides(env, overrides, nil)
	attachEnvFlags(env, resourceLimits, blocksString, not inheritHost and cleanOv)
	if readOnly then
		table.freeze(env)
		if cleanVmEnvs[env] and isDeepPlainFrozen(env) then
			deepFrozenCleanEnvs[env] = true
		end
		return env
	end
	local mt: any
	if libBacking == nil or allowed == nil then
		mt = if inheritHost then HOST_ENV_MT else PURE_ENV_MT
	elseif inheritHost then
		local fh = table.freeze({ backing = libBacking, allowed = allowed })
		mt = table.freeze({
			__metatable = "locked",
			__index = function(_tbl: any, k: any): any
				return lookupFilteredHost(fh.backing, fh.allowed, k)
			end,
		})
		filteredHostEnv[mt] = fh :: any
	else
		mt = table.freeze({ __metatable = "locked", __index = libBacking })
		envBackingTable[mt] = libBacking
	end
	envMetaMap[env] = mt
	return setmetatable(env, mt) :: any
end

local PURE_SANDBOX_MT = table.freeze({ __metatable = "locked", __index = pureGlobals })
envBackingTable[PURE_SANDBOX_MT] = pureGlobals

local function sandbox(baseEnv: { [any]: any }?, overrides: { [any]: any }?): { [any]: any }
	if baseEnv ~= nil and type(baseEnv) ~= "table" then
		argError("sandbox baseEnv must be a table", 2)
	elseif overrides ~= nil and type(overrides) ~= "table" then
		argError("sandbox overrides must be a table", 2)
	end
	local backing: { [any]: any }, env: { [any]: any }, hideBackingMath =
		if baseEnv ~= nil then baseEnv else pureGlobals, {}, false
	env._G = env
	if overrides == nil or (overrides :: { [any]: any }).math == nil then
		if baseEnv == nil then
			env.math = createIsolatedMath()
		elseif backing.math == math or isolatedMathTables[backing.math] == true then
			env.math, hideBackingMath = createIsolatedMath(), true
		end
	end
	copyOverrides(env, overrides, nil)
	local mt: any = PURE_SANDBOX_MT
	if baseEnv ~= nil then
		local mtCache = if hideBackingMath then cachedForkMtHideMath else cachedForkMt
		mt = mtCache[backing]
		if mt == nil then
			local hideMath = hideBackingMath
			mt = table.freeze({
				__metatable = "locked",
				__index = function(selfObj: any, k: any): any
					local hidden = envHiddenKeys[selfObj]
					return if k == "_G"
							or (hideMath and k == "math")
							or (hidden ~= nil and hidden[k])
						then nil
						else backing[k]
				end,
			})
			envBackingTable[mt], mtCache[backing] = backing, mt
			if hideMath then
				envHideMath[mt] = true
			end
		end
	end
	envMetaMap[env] = mt
	attachEnvFlags(
		env,
		if baseEnv ~= nil then envResourceLimits[baseEnv] else nil,
		baseEnv ~= nil and envBlocksStringMethods[baseEnv] == true,
		(baseEnv == nil or cleanVmEnvs[baseEnv] == true)
			and (overrides == nil or not scanForHostWrappers(overrides, false))
	)
	return setmetatable(env, mt) :: any
end

local function cloneReadOnlyEnv(
	baseEnv: { [any]: any },
	overrides: { [any]: any }?,
	hiddenKeys: { [string]: boolean }?
): { [any]: any }
	local env: { [any]: any } = table.clone(baseEnv)
	env._G = env
	if overrides == nil or (overrides :: { [any]: any }).math == nil then
		local baseMath = rawget(env, "math")
		if baseMath == math or isolatedMathTables[baseMath] == true then
			env.math = createIsolatedMath()
		end
	end
	if hiddenKeys ~= nil then
		for hk in hiddenKeys do
			env[hk] = nil
		end
	end
	copyOverrides(env, overrides, nil)
	attachEnvFlags(
		env,
		envResourceLimits[baseEnv],
		envBlocksStringMethods[baseEnv] == true,
		cleanVmEnvs[baseEnv] == true and (overrides == nil or not scanForHostWrappers(overrides, false))
	)
	table.freeze(env)
	if cleanVmEnvs[env] and isDeepPlainFrozen(env) then
		deepFrozenCleanEnvs[env] = true
	end
	return env
end

@native
local function lookupEnvChainStatic(env: { [any]: any }, key: string): (any, boolean)
	local cur: any = env
	for _ = 1, 8 do
		if type(cur) ~= "table" then
			return nil, false
		end
		local hidden = envHiddenKeys[cur]
		if hidden ~= nil and hidden[key] then
			return nil, true
		end
		local roInfo = roProxyData[cur]
		if roInfo ~= nil then
			if roInfo.overrideKeys[key] then
				return roInfo.store[key], true
			elseif roInfo.libBacking ~= nil and roInfo.allowed ~= nil then
				return lookupFilteredHost(roInfo.libBacking, roInfo.allowed, key), true
			end
			cur = hostBackedGlobals
			continue
		end
		local v = rawget(cur, key)
		if v ~= nil then
			return v, true
		elseif cur == pureGlobals then
			return nil, true
		elseif cur == hostBackedGlobals then
			return if key == "_G" then nil else resolveHostGlobalFallback(key), key ~= "_G"
		end
		local mt = envMetaMap[cur] or getmetatable(cur)
		if mt == nil then
			return nil, true
		elseif mt == PURE_ENV_MT or mt == HOST_ENV_MT then
			cur = if mt == PURE_ENV_MT then pureGlobals else hostBackedGlobals
		elseif type(mt) ~= "table" then
			return nil, false
		elseif filteredHostEnv[mt] ~= nil then
			local fh = filteredHostEnv[mt]
			if key == "_G" then
				return nil, false
			end
			return lookupFilteredHost(fh.backing, fh.allowed, key), true
		elseif envBackingTable[mt] ~= nil then
			local backing = envBackingTable[mt]
			if key == "math" and envHideMath[mt] then
				return nil, true
			elseif backing ~= pureGlobals and not table.isfrozen(backing) and roProxyData[backing] == nil then
				return nil, false
			end
			cur = backing
		elseif not table.isfrozen(mt) or (rawget(mt, "__metatable") == nil and not table.isfrozen(cur)) then
			return nil, false
		else
			local idx = rawget(mt, "__index")
			if idx == nil then
				return nil, true
			elseif
				type(idx) == "table"
				and (idx == pureGlobals or idx == hostBackedGlobals or table.isfrozen(idx) or roProxyData[idx] ~= nil)
			then
				cur = idx
			else
				return nil, false
			end
		end
	end
	return nil, false
end

local function isSafeRootMatch(rootName: string, val: any, expected: any): boolean
	if rootName == "math" and isolatedMathTables[val] == true then
		return true
	elseif val == expected or (val ~= nil and HOST_WRAPPERS[val] == expected) then
		return if type(expected) == "table" then table.isfrozen(expected) else true
	end
	return false
end
local defaultPureSafeRootsMask: number? = nil
local function resolveEffectiveResourceLimits(env: any, loadOpts: LoadOptions?): ResourceLimits?
	if loadOpts ~= nil and loadOpts.resourceLimits ~= nil then
		return if (loadOpts.resourceLimits :: any) == false then nil else loadOpts.resourceLimits :: ResourceLimits
	end
	return if env ~= nil then envResourceLimits[env] else nil
end
local function applyRlSafeMask(mask: number, rl: ResourceLimits?): number
	if rl == nil or type(rl) ~= "table" then
		return mask
	end
	local hasStrOrMem = rl.maxStringLength ~= nil or rl.maxMemoryBytes ~= nil
	local clear = bit32.bor(
		ROOT_BITS.string,
		if rl.maxTableSize ~= nil or hasStrOrMem then ROOT_BITS.table else 0,
		if rl.maxBufferSize ~= nil or hasStrOrMem then ROOT_BITS.buffer else 0,
		if rl.maxMemoryBytes ~= nil or rl.maxTableSize ~= nil then ROOT_BITS.rawset else 0,
		if hasStrOrMem then ROOT_BITS.tostring else 0
	)
	return bit32.band(mask, bit32.bnot(clear))
end
@native
local function computeDefaultSafeRootsMask(loadOpts: LoadOptions?): number
	if loadOpts ~= nil and (loadOpts.safeEnv == false or (loadOpts.getGlobal ~= nil and loadOpts.safeEnv ~= true)) then
		return 0
	end
	local base = defaultPureSafeRootsMask
	if base == nil then
		local m = ROOT_BITS.math
		for rootName, bit in ROOT_BITS do
			local expected = SAFE_ROOT_VALUES[rootName]
			if expected ~= nil and isSafeRootMatch(rootName, pureGlobals[rootName], expected) then
				m = bit32.bor(m, bit)
			end
		end
		defaultPureSafeRootsMask, base = m, m
	end
	return applyRlSafeMask(base :: number, resolveEffectiveResourceLimits(nil, loadOpts))
end
@native
local function computeRawSafeRootsMask(env: any, forceDynamicSafe: boolean): number
	local mask = 0
	for rootName, bit in ROOT_BITS do
		local expected = if rootName == "Vector3" then HostEnv.getHostEnv().Vector3 else SAFE_ROOT_VALUES[rootName]
		if expected ~= nil then
			local v, staticOk = lookupEnvChainStatic(env, rootName)
			local candidate = if staticOk then v elseif forceDynamicSafe then rawget(env, rootName) else nil
			if (staticOk or forceDynamicSafe) and isSafeRootMatch(rootName, candidate, expected) then
				mask = bit32.bor(mask, bit)
			end
		end
	end
	return mask
end
local function getFrozenBaseSafeMask(backing: any): number
	local cached = cachedFrozenBaseSafeMask[backing]
	if cached == nil then
		cached = computeRawSafeRootsMask(backing, false)
		cachedFrozenBaseSafeMask[backing] = cached
	end
	return cached
end
@native
local function computeSafeRootsMask(env: any, loadOpts: LoadOptions?): number
	if
		type(env) ~= "table"
		or (loadOpts ~= nil and (loadOpts.safeEnv == false or (loadOpts.getGlobal ~= nil and loadOpts.safeEnv ~= true)))
	then
		return 0
	end
	local mt = envMetaMap[env] or getmetatable(env)
	local mask = if roProxyData[env] == nil
			and mt == nil
			and table.isfrozen(env)
		then getFrozenBaseSafeMask(env)
		else computeRawSafeRootsMask(env, loadOpts ~= nil and loadOpts.safeEnv == true)
	if envBlocksStringMethods[env] then
		mask = bit32.band(mask, bit32.bnot(ROOT_BITS.string))
	end
	if roProxyData[env] ~= nil then
		mask = bit32.band(mask, bit32.bnot(ROOT_BITS.rawset))
	end
	return applyRlSafeMask(mask, resolveEffectiveResourceLimits(env, loadOpts))
end

local function resolveImportConstant(proto: Proto, env: { [any]: any }, iid: number, safeRootsMask: number): any
	local count, id0, id1, id2 = BytecodeCodec.decomposeImportId(iid)
	if count < 1 then
		return nil
	end
	local kValues = proto.kValues
	local rootKey = kValues[id0 + 1]
	local rb = if type(rootKey) == "string" then ROOT_BITS[rootKey] else nil
	if rb == nil or not bit32.btest(safeRootsMask, rb) then
		return nil
	end
	local r: any
	if rootKey == "math" then
		local envMath, okMath = lookupEnvChainStatic(env, "math")
		r = if okMath and envMath ~= nil then envMath else SAFE_ROOT_VALUES.math
	else
		r = if rootKey == "Vector3" then HostEnv.getHostEnv().Vector3 else SAFE_ROOT_VALUES[rootKey]
	end
	for p = 2, count do
		if type(r) ~= "table" or not table.isfrozen(r) or getmetatable(r :: any) ~= nil then
			return nil
		end
		r = r[kValues[(if p == 2 then id1 else id2) + 1]]
	end
	return r
end

local function resolveGetImportSlow(meta: ClosureMeta, ctx: ModuleContext, pdata: PredecodedProto, pc: number): any
	local count, id0, id1, id2 = BytecodeCodec.decomposeImportId(pdata.auxVal[pc])
	local kValues, env, wr = pdata.kValues, meta.env, ctx.resourceLimitWrappers
	local rootKey = kValues[id0 + 1]
	if rootKey == "_G" then
		invalidateEnvAll(ctx, env)
	end
	local r = wrapExtractedValue(if ctx.getGlobal ~= nil then ctx.getGlobal(rootKey, env) else env[rootKey], wr)
	if count == 1 then
		return r
	end
	r = wrapExtractedValue(r[kValues[id1 + 1]], wr)
	return if count == 2 then r else wrapExtractedValue(r[kValues[id2 + 1]], wr)
end
local function formatChunkSrc(name: string, isRawSource: boolean?): string
	if not isRawSource then
		local prefix = string.sub(name, 1, 1)
		if prefix == "=" then
			return string.sub(name, 2, 256)
		elseif prefix == "@" then
			return if #name - 1 <= 255 then string.sub(name, 2) else ("..." .. string.sub(name, #name - 251))
		end
	end
	local nl = string.find(name, "[\r\n]")
	local preview = if nl
		then string.sub(name, 1, math.min(nl - 1, 241)) .. "..."
		elseif #name > 241 then string.sub(name, 1, 241) .. "..."
		else name
	return string.format('[string "%s"]', preview)
end
local function getActiveCalls(ctx: ModuleContext): number
	local activeThreads, total = ctx.activeThreads, 0
	if activeThreads ~= nil then
		for co, count in activeThreads do
			if coroutine.status(co) == "dead" then
				activeThreads[co] = nil
			else
				total += count
			end
		end
	end
	ctx.activeCallCount = total
	return total
end
@native
local function addActiveCall(ctx: ModuleContext, co: thread, delta: number)
	local activeThreads = ctx.activeThreads
	if delta > 0 then
		activeThreads = activeThreads or weakK()
		ctx.activeThreads = activeThreads
		local tbl = activeThreads :: { [thread]: number }
		tbl[co], ctx.activeCallCount = (tbl[co] or 0) + delta, ctx.activeCallCount + delta
	elseif activeThreads ~= nil then
		local prev = activeThreads[co] or 0
		local nxt = prev + delta
		activeThreads[co], ctx.activeCallCount =
			if nxt > 0 then nxt else nil :: any,
			if nxt > 0 then ctx.activeCallCount + delta else math.max(0, ctx.activeCallCount - prev)
	end
end

local validateCompileOptions: (raw: unknown, errLevel: number) -> ()
local validateLoadOptions: (raw: unknown, errLevel: number) -> ()
do
	local VALID_COMPILE_OPTION_KEYS = setFromWords(
		"optimizationLevel debugLevel typeInfoLevel coverageLevel vectorLib vectorCtor vectorType vectorPrecision mutableGlobals userdataTypes librariesWithKnownMembers libraryMemberTypeCb libraryMemberConstantCb disabledBuiltins encoder dumpFlags flags parse maxInstructions allowDirectives"
	)
	local COMPILE_LEVELS: { [string]: number } = table.freeze({
		optimizationLevel = 2,
		debugLevel = 2,
		typeInfoLevel = 1,
		coverageLevel = 2,
		vectorPrecision = 1,
	}) :: any
	local LOAD_MODES = setFromWords("text binary auto")
	local validatedFrozenCompileOpts: { [any]: boolean } = weakK()

	local function checkKeys(tbl: { [any]: any }, valid: { [any]: boolean }, msgPrefix: string, errLevel: number)
		for k in tbl do
			if not valid[k] then
				argError(msgPrefix .. tostring(k) .. Suggest.hint(k, valid), if errLevel > 0 then errLevel + 1 else 0)
			end
		end
	end
	local function isValidStringArray(v: any): boolean
		if type(v) ~= "table" then
			return false
		end
		for k, item in v :: { [any]: any } do
			if not isFiniteNonNeg(k) or k < 1 or math.floor(k) ~= k or type(item) ~= "string" then
				return false
			end
		end
		return true
	end
	local function checkFields(optsMap: { [any]: any }, words: string, want: string, prefix: string, errLevel: number)
		local lvl = if errLevel > 0 then errLevel + 1 else 0
		for name in string.gmatch(words, "%S+") do
			local v = optsMap[name]
			if v == nil then
				continue
			end
			local bad, desc = false, want
			if want == "fnum" then
				bad, desc = not isFiniteNonNeg(v), "non-negative finite number"
			elseif want == "posint" then
				bad, desc = not isFiniteNonNeg(v) or v < 1 or math.floor(v) ~= v, "positive finite integer"
			elseif want == "nnint" then
				bad, desc = not isFiniteNonNeg(v) or math.floor(v) ~= v, "non-negative integer"
			elseif want == "strarr" then
				bad, desc = not isValidStringArray(v), "array of strings"
			else
				bad = type(v) ~= want
			end
			if bad then
				argError(prefix .. name .. ": expected " .. desc, lvl)
			end
		end
	end

	local function checkCompile(raw: unknown, errLevel: number)
		if raw == nil or validatedFrozenCompileOpts[raw] then
			return
		elseif type(raw) ~= "table" then
			argError("invalid compile options: expected table", errLevel)
		end
		local optsMap = raw :: { [any]: any }
		checkKeys(optsMap, VALID_COMPILE_OPTION_KEYS, "Unknown CompileOptions key: ", errLevel)
		for name, maxL in COMPILE_LEVELS do
			local v = optsMap[name]
			if v ~= nil and (not isFiniteNonNeg(v) or v > maxL or v ~= math.floor(v)) then
				argError(string.format("Invalid CompileOptions.%s: expected integer in 0..%d", name, maxL), errLevel)
			end
		end
		local pfx = "Invalid CompileOptions."
		checkFields(optsMap, "vectorLib vectorCtor vectorType", "string", pfx, errLevel)
		checkFields(optsMap, "libraryMemberTypeCb libraryMemberConstantCb", "function", pfx, errLevel)
		checkFields(optsMap, "dumpFlags", "nnint", pfx, errLevel)
		checkFields(optsMap, "maxInstructions", "posint", pfx, errLevel)
		checkFields(optsMap, "parse flags", "table", pfx, errLevel)
		checkFields(optsMap, "allowDirectives", "boolean", pfx, errLevel)
		checkFields(
			optsMap,
			"mutableGlobals userdataTypes librariesWithKnownMembers disabledBuiltins",
			"strarr",
			pfx,
			errLevel
		)
		local enc, flags = optsMap.encoder, optsMap.flags
		if
			enc ~= nil
			and type(enc) ~= "function"
			and not (type(enc) == "table" and type((enc :: any).encode) == "function")
		then
			argError("Invalid CompileOptions.encoder: expected function or { encode = function }", errLevel)
		end
		if flags ~= nil then
			local knownFlags = BytecodeDefs.CompilerFlags :: { [string]: any }
			for fk, fv in flags :: { [any]: any } do
				local dv = if type(fk) == "string" then knownFlags[fk] else nil
				if dv == nil then
					argError("Unknown compiler flag: " .. tostring(fk) .. Suggest.hint(fk, knownFlags), errLevel)
				elseif
					type(fv) ~= type(dv)
					or (type(fv) == "number" and (not isFiniteNonNeg(fv) or fv ~= math.floor(fv)))
				then
					argError("Invalid compiler flag value for " .. tostring(fk), errLevel)
				end
			end
		end
		if table.isfrozen(raw :: any) then
			validatedFrozenCompileOpts[raw] = true
		end
	end
	validateCompileOptions = checkCompile
	validateLoadOptions = function(raw: unknown, errLevel: number)
		if raw == nil then
			return
		elseif type(raw) ~= "table" then
			argError("invalid load options: expected table", errLevel)
		end
		local nextLevel, optsMap = if errLevel > 0 then errLevel + 1 else 0, raw :: { [any]: any }
		for k in optsMap do
			if not VALID_LOAD_OPTION_KEYS[k] then
				argError("unknown load option: " .. tostring(k) .. Suggest.hint(k, VALID_LOAD_OPTION_KEYS), errLevel)
			end
		end
		for k, v in optsMap do
			if k == "name" then
				if type(v) ~= "string" then
					argError("invalid chunk name: expected string", errLevel)
				end
			elseif k == "env" then
				if type(v) ~= "table" then
					argError("invalid env table", errLevel)
				end
			elseif k == "decoder" then
				if type(v) ~= "function" and not (type(v) == "table" and type((v :: any).decode) == "function") then
					argError("invalid decoder: expected function or table with decode method", errLevel)
				end
			elseif k == "mode" then
				if not LOAD_MODES[v] then
					argError("invalid load mode: " .. tostring(v) .. Suggest.hint(v, LOAD_MODES), errLevel)
				end
			elseif k == "compile" then
				checkCompile(v, nextLevel)
			elseif k == "interruptInterval" then
				if not isFiniteNonNeg(v) or v < 1 or math.floor(v) ~= v then
					argError("invalid interruptInterval: expected positive finite integer", errLevel)
				end
			elseif k == "safeEnv" then
				if type(v) ~= "boolean" then
					argError("invalid safeEnv: expected boolean", errLevel)
				end
			elseif k == "instructionLimit" or k == "callLimit" or k == "timeout" then
				if not isFiniteNonNeg(v) then
					argError("invalid " .. (k :: string) .. ": expected non-negative finite number", errLevel)
				end
			elseif
				k == "interrupt"
				or k == "getGlobal"
				or k == "setGlobal"
				or k == "onCall"
				or k == "onReturn"
				or k == "onLine"
				or k == "onBreak"
			then
				if type(v) ~= "function" then
					argError("invalid " .. (k :: string) .. ": expected function", errLevel)
				end
			elseif k == "resourceLimits" then
				if v ~= false then
					validateResourceLimits(v, nextLevel)
				end
			end
		end
	end
end

local function createModuleContext(
	protos: { Proto },
	templates: { [number]: ProtoTemplate },
	shortSrc: string,
	env: { [any]: any },
	safeRootsMask: number,
	needsHostWrappers: boolean,
	loadOpts: LoadOptions?,
	skipValidate: boolean?,
	ownsEnv: boolean?,
	skipEnvGroup: boolean?
): ModuleContext
	if loadOpts == nil and ownsEnv == true then
		local ctx: ModuleContext = {
			protos = protos,
			templates = templates,
			predecoded = {},
			threadedProtos = {},
			policyEpoch = 1,
			env = env,
			ownsEnv = true,
			safeenv = safeRootsMask ~= 0,
			safeRootsMask = safeRootsMask,
			needsHostWrappers = needsHostWrappers,
			shortSrc = shortSrc,
			isGuarded = false,
			hasLimits = false,
			insnCount = 0,
			effectiveCallLimit = 20000,
			activeCallCount = 0,
			interruptInterval = 4096,
			nextInterrupt = 4096,
			interrupted = false,
			hasDebugHooks = false,
			hasLineHook = false,
			envInitialKeys = 0,
			hasWriteLimits = false,
			memBytes = 0,
			blockStringMethods = false,
		}
		if skipEnvGroup ~= true then
			local group: { [ModuleContext]: boolean } = setmetatable({}, WEAK_K) :: any
			group[ctx] = true
			envContexts[env], ctx.envGroup = group, group
		end
		return ctx
	end
	local o: any = loadOpts or EMPTY_OPT_TBL
	if loadOpts ~= nil and not skipValidate then
		validateLoadOptions(loadOpts, 0)
	end
	local interruptInterval: number, explicitNoRl = o.interruptInterval or 4096, o.resourceLimits == false
	local loadRl: ResourceLimits? = if not explicitNoRl and o.resourceLimits ~= nil
		then validateResourceLimits(o.resourceLimits, 0)
		else nil
	local effectiveRl: ResourceLimits? = if explicitNoRl then nil else (loadRl or envResourceLimits[env])
	local rl: any = effectiveRl or EMPTY_OPT_TBL
	local hasLimits = o.instructionLimit ~= nil or o.interrupt ~= nil or o.timeout ~= nil or o.callLimit ~= nil
	local hasLineHook = o.onLine ~= nil
	local hasDebugHooks = o.onCall ~= nil or o.onReturn ~= nil or hasLineHook or o.onBreak ~= nil
	local blockStringMethods = envBlocksStringMethods[env] == true
	local envInitialKeys = 0
	if rl.maxTableSize ~= nil then
		for _ in hostNext, env do
			envInitialKeys += 1
		end
	end
	local ctx: ModuleContext = {
		protos = protos,
		templates = templates,
		predecoded = {},
		threadedProtos = {},
		policyEpoch = 1,
		env = env,
		ownsEnv = ownsEnv == true,
		safeenv = safeRootsMask ~= 0,
		safeRootsMask = safeRootsMask,
		needsHostWrappers = needsHostWrappers or effectiveRl ~= nil or (explicitNoRl and envResourceLimits[env] ~= nil),
		shortSrc = shortSrc,
		isGuarded = hasLimits or hasDebugHooks or effectiveRl ~= nil or blockStringMethods,
		hasLimits = hasLimits,
		insnCount = 0,
		insnLimit = o.instructionLimit,
		callLimit = o.callLimit,
		effectiveCallLimit = o.callLimit or 20000,
		activeCallCount = 0,
		timeout = o.timeout,
		interrupt = o.interrupt,
		interruptInterval = interruptInterval,
		nextInterrupt = interruptInterval,
		interrupted = false,
		safeEnvOpt = o.safeEnv,
		getGlobal = o.getGlobal,
		setGlobal = o.setGlobal,
		hasDebugHooks = hasDebugHooks,
		hasLineHook = hasLineHook,
		onCall = o.onCall,
		onReturn = o.onReturn,
		onLine = o.onLine,
		onBreak = o.onBreak,
		resourceLimits = effectiveRl,
		maxStringLength = rl.maxStringLength,
		maxTableSize = rl.maxTableSize,
		envInitialKeys = envInitialKeys,
		maxMemoryBytes = rl.maxMemoryBytes,
		hasWriteLimits = rl.maxMemoryBytes ~= nil or rl.maxTableSize ~= nil,
		memBytes = 0,
		blockStringMethods = blockStringMethods,
		resourceLimitWrappers = if effectiveRl ~= nil then getRlArtifact(effectiveRl).wrappers else nil,
	}
	if ownsEnv == true then
		local group: { [ModuleContext]: boolean } = setmetatable({}, WEAK_K) :: any
		group[ctx] = true
		envContexts[env], ctx.envGroup = group, group
	elseif not table.isfrozen(env) and roProxyData[env] == nil then
		local existingGroup = envContexts[env]
		if existingGroup ~= nil then
			for otherCtx in existingGroup do
				bumpPolicyEpoch(otherCtx)
			end
		end
		local group = existingGroup or weakK()
		envContexts[env], (group :: { [ModuleContext]: boolean })[ctx], ctx.envGroup = group, true, group
	end
	return ctx
end

local function resetModuleContext(ctx: ModuleContext)
	ctx.insnCount, ctx.startClock, ctx.nextInterrupt, ctx.interrupted, ctx.memBytes, ctx.budgetAbortErr =
		0, nil, ctx.interruptInterval, false, 0, nil
end
local function buildDebugFrameInfo(meta: ClosureMeta, depth: number, pc: number): Types.DebugFrameInfo
	local proto = meta.proto
	local dname = proto.debugname
	return {
		source = meta.ctx.shortSrc,
		line = getLineForPc(proto, pc),
		name = if dname and #dname > 0 and dname ~= "(main)" then dname else nil,
		numparams = proto.numparams,
		isvararg = proto.isvararg,
		depth = depth,
	}
end
local OP_LENGTHS, LOP_COVERAGE_CODE = BytecodeDefs.opLengths, BytecodeDefs.Opcodes.LOP_COVERAGE
local function vmGetCoverage(fn: (...any) -> ...any): { Types.CoverageEntry }?
	local meta = getClosureMeta(fn)
	if not meta then
		return nil
	end
	local ctx, entries: { Types.CoverageEntry } = meta.ctx, {}
	local covMap = ctx.coverage
	for _, proto in ctx.protos do
		local code, protoCov = proto.code, if covMap then covMap[proto.id + 1] else nil
		local hits: { [number]: number }?, totalHits, pc, clen = nil, 0, 1, #code
		while pc <= clen do
			local op = bit32.band(code[pc], 0xff)
			if op == LOP_COVERAGE_CODE then
				local map: { [number]: number } = hits or {}
				local line, count = getLineForPc(proto, pc), if protoCov then (protoCov[pc] or 0) else 0
				hits, map[line], totalHits = map, (map[line] or 0) + count, totalHits + count
			end
			pc += OP_LENGTHS[op] or 1
		end
		if hits ~= nil then
			entries[#entries + 1] =
				{ name = proto.debugname, lineDefined = proto.linedefined or 0, hits = hits, totalHits = totalHits }
		end
	end
	return entries
end
local function vmGetUpvalues(fn: (...any) -> ...any): { Types.UpvalueInfo }?
	local meta = getClosureMeta(fn)
	if not meta then
		return nil
	end
	local upvals, mut, names = meta.upvals, meta.upvalMutable, meta.proto.upvalues
	local n = meta.proto.nups
	local out: { Types.UpvalueInfo } = table.create(n) :: { Types.UpvalueInfo }
	for i = 1, n do
		local uv = upvals[i]
		local val = if mut ~= nil and not mut[i] then uv else (uv[1] :: { any })[uv[2] :: number]
		out[i] = { index = i, name = if names then names[i] else nil, value = val }
	end
	return out
end
local function vmSetUpvalue(fn: (...any) -> ...any, index: number, value: any): boolean
	local meta = if type(fn) == "function"
			and type(index) == "number"
			and index == math.floor(index)
			and index >= 1
		then getClosureMeta(fn)
		else nil
	if not meta or index > meta.proto.nups then
		return false
	end
	local m = meta :: ClosureMeta
	local mut = m.upvalMutable
	if mut ~= nil and not mut[index] then
		m.upvals[index] = value
		m.ctx.dupClosureCache = nil
		bumpPolicyEpoch(m.ctx)
	else
		local uv = m.upvals[index]
		if not uv then
			return false
		end
		uv[1][uv[2]], uv[4], m.ctx.dupClosureCache = value, nil, nil
	end
	if isHostTaintType(value) then
		if not m.ctx.needsHostWrappers then
			m.ctx.needsHostWrappers = true
			bumpPolicyEpoch(m.ctx)
		end
		markEnvNeedsHostWrappers(m.ctx.env)
	end
	return true
end
@native
local function computeModuleUpvalMutability(ctx: ModuleContext): { [number]: { boolean } }
	local existing = ctx.upvalMutableByProto
	if existing ~= nil then
		return existing
	end
	local protos = ctx.protos
	local nprotos = #protos
	local mutMap: { [number]: { boolean } } = table.create(nprotos) :: any
	for i = 1, nprotos do
		local p = protos[i]
		mutMap[p.id + 1] = table.create(p.nups, false)
	end
	local opcodes = BytecodeDefs.Opcodes
	local LOP_NEWCLOSURE, LOP_DUPCLOSURE, LOP_SETUPVAL =
		opcodes.LOP_NEWCLOSURE, opcodes.LOP_DUPCLOSURE, opcodes.LOP_SETUPVAL
	local LCT_VAL, LCT_REF = BytecodeDefs.Captures.LCT_VAL, BytecodeDefs.Captures.LCT_REF
	local OP_LENGTHS = BytecodeDefs.opLengths
	local changed = true
	while changed do
		changed = false
		for i = 1, nprotos do
			local p = protos[i]
			local pMut = mutMap[p.id + 1]
			local pcode, clen = p.code, #p.code
			local ci = 1
			while ci <= clen do
				local insn = pcode[ci]
				local op = bit32.band(insn, 0xff)
				if op == LOP_NEWCLOSURE or op == LOP_DUPCLOSURE then
					local dRaw = bit32.rshift(insn, 16)
					if dRaw >= 32768 then
						dRaw -= 65536
					end
					local childFid = if op == LOP_DUPCLOSURE then p.kValues[dRaw + 1] else p.p[dRaw + 1]
					local childProto = protos[childFid + 1]
					local childMut = mutMap[childProto.id + 1]
					local nups = childProto.nups
					for ui = 1, nups do
						local capInsn = pcode[ci + ui]
						local capType = bit32.band(bit32.rshift(capInsn, 8), 0xff)
						local capReg = bit32.band(bit32.rshift(capInsn, 16), 0xff) + 1
						if not childMut[ui] then
							if capType == LCT_REF or (capType ~= LCT_VAL and pMut[capReg]) then
								childMut[ui] = true
								changed = true
							end
						end
					end
					ci += 1 + nups
				elseif op == LOP_SETUPVAL then
					local bRaw = bit32.band(bit32.rshift(insn, 16), 0xff)
					if not pMut[bRaw + 1] then
						pMut[bRaw + 1] = true
						changed = true
					end
					ci += 1
				else
					ci += OP_LENGTHS[op] or 1
				end
			end
		end
	end
	ctx.upvalMutableByProto = mutMap
	return mutMap
end

local VOP: { [string]: number }, RAW_TO_VOP: { number } = (function(): ({ [string]: number }, { number })
	local vop: { [string]: number }, rawToVop: { number } = {}, table.create(128, 95)
	local idx = 0
	for name in
		string.gmatch(
			"MOVE LOADN LOADK ADDK SUBK MULK MODK FORNLOOP GETTABLEKS SETTABLEKS CALL NAMECALL_CALL GETTABLEKS_CALL GETIMPORT_CALL RETURN ADD LOADN_JUMPIFCMP ADDK_FORNLOOP ADD_FORNLOOP AFFINE_K ADDK_JUMPBACK GETTABLE_JUMPIFCMP JUMPIFNOT JUMPIF JUMP JUMPBACK GETIMPORT GETTABLE GETTABLEN SUB MUL MOD JUMPIFLT JUMPIFLE JUMPIFEQ JUMPIFNOTEQ JUMPIFNOTLE JUMPIFNOTLT SETTABLE SETTABLEN GETUPVAL SETUPVAL GETGLOBAL SETGLOBAL NAMECALL FASTCALL1 FASTCALL2 FASTCALL2K FASTCALL3 FASTCALL NEWCLOSURE DUPCLOSURE CLOSEUPVALS FORGLOOP DUPTABLE NEWTABLE SETLIST FORNPREP FORGPREP FASTPCALL LOADNIL LOADB DIV POW IDIV DIVK POWK IDIVK AND OR ANDK ORK NOT MINUS LENGTH CONCAT PREPVARARGS JUMPXEQKNIL JUMPXEQKB JUMPXEQKN JUMPXEQKS FORGPREP_INEXT FORGPREP_NEXT GETVARARGS LOADKX JUMPX SUBRK DIVRK GETUDATAKS SETUDATAKS NAMECALLUDATA CMPPROTO COVERAGE BREAK CAPTURE NOP NATIVECALL NEWCLASSMEMBER NEWCLASS CONSTRUCT FINCONSTRUCT GETPRIVATEFIELD SETPRIVATEFIELD FORNLOOP_SLOW",
			"%S+"
		)
	do
		vop[name] = idx
		idx += 1
	end
	vop.CALLFB = vop.CALL
	table.freeze(vop)
	for name, opId in (BytecodeDefs.Opcodes :: unknown) :: { [string]: number } do
		local v = vop[string.sub(name, 5)]
		if v ~= nil then
			rawToVop[opId + 1] = v
		end
	end
	table.freeze(rawToVop)
	return vop, rawToVop
end)()

return table.freeze({
	VOP = VOP,
	RAW_TO_VOP = RAW_TO_VOP,
	closureMeta = closureMeta,
	getClosureMeta = getClosureMeta,
	ROOT_BITS = ROOT_BITS,
	ROOT_BIT_IPAIRS = ROOT_BIT_IPAIRS,
	ROOT_BIT_PCALL = ROOT_BIT_PCALL,
	SAFE_INVALIDATION_KEYS = SAFE_INVALIDATION_KEYS,
	SAFE_ROOT_VALUES = SAFE_ROOT_VALUES,
	ALL_SAFE_ROOTS = ALL_SAFE_ROOTS,
	BUILTIN_ROOT_BIT = BUILTIN_ROOT_BIT,
	isPureEnvMt = function(env: any): boolean
		return envMetaMap[env] == PURE_ENV_MT
	end,
	HOST_WRAPPERS = HOST_WRAPPERS,
	resolveHostFuncName = resolveHostFuncName,
	makeCProto = makeCProto,
	findNearestLuaFrame = findNearestLuaFrame,
	hostError = hostError,
	argError = argError,
	registerCallerErrorSource = registerCallerErrorSource,
	hostPcall = hostPcall,
	hostXpcall = hostXpcall,
	hostNext = hostNext,
	getThreadState = getThreadState,
	getActiveThreadState = getActiveThreadState,
	getActiveCalls = getActiveCalls,
	addActiveCall = addActiveCall,
	getLineForPc = getLineForPc,
	getDecodedLineInfo = getDecodedLineInfo,
	resolveShadowedInstanceMethod = resolveShadowedInstanceMethod,
	createEnvironment = createEnvironment,
	createPrivateCleanEnv = function(): { [any]: any }
		local env: { [any]: any } = {}
		env._G, envMetaMap[env], cleanVmEnvs[env] = env, PURE_ENV_MT, true
		return setmetatable(env, PURE_ENV_MT) :: any
	end,
	createIsolatedMath = createIsolatedMath,
	sandbox = sandbox,
	cloneReadOnlyEnv = cloneReadOnlyEnv,
	setFromWords = setFromWords,
	isFiniteNonNeg = isFiniteNonNeg,
	validateResourceLimits = validateResourceLimits,
	validateLibrariesList = validateLibrariesList,
	hideEnvKey = function(env: { [any]: any }, key: any)
		local hidden = envHiddenKeys[env] or {}
		envHiddenKeys[env], hidden[key] = hidden, true
	end,
	unhideEnvKey = function(env: { [any]: any }, key: any)
		if envHiddenKeys[env] ~= nil then
			envHiddenKeys[env][key] = nil
		end
	end,
	bumpPolicyEpoch = bumpPolicyEpoch,
	setOnPolicyEpochBump = function(fn: (() -> ())?)
		onPolicyEpochBump = fn
	end,
	isTrackedEnv = function(tbl: any): boolean
		return envContexts[tbl] ~= nil
	end,
	envContexts = envContexts,
	cleanVmEnvs = cleanVmEnvs,
	envResourceLimits = envResourceLimits,
	roProxyData = roProxyData,
	lockedMetaMap = lockedMetaMap,
	resolveLiveMetatable = resolveLiveMetatable,
	getInternalMetatable = getInternalMetatable,
	recordLockedMetatable = recordLockedMetatable,
	computeDefaultSafeRootsMask = computeDefaultSafeRootsMask,
	computeSafeRootsMask = computeSafeRootsMask,
	envNeedsHostWrappers = envNeedsHostWrappers,
	scanForHostWrappers = scanForHostWrappers,
	stripVmChunkPrefix = stripVmChunkPrefix,
	wrapExtractedValue = wrapExtractedValue,
	invalidateEnvRoot = invalidateEnvRoot,
	invalidateEnvAll = invalidateEnvAll,
	resolveImportConstant = resolveImportConstant,
	resolveGetImportSlow = resolveGetImportSlow,
	formatChunkSrc = formatChunkSrc,
	validateCompileOptions = validateCompileOptions,
	validateLoadOptions = validateLoadOptions,
	createModuleContext = createModuleContext,
	computeModuleUpvalMutability = computeModuleUpvalMutability,
	buildDebugFrameInfo = buildDebugFrameInfo,
	buildSnapshotFrame = buildSnapshotFrame,
	recordDeadSnapshot = recordDeadSnapshot,
	vmGetCoverage = vmGetCoverage,
	vmGetUpvalues = vmGetUpvalues,
	vmSetUpvalue = vmSetUpvalue,
	resetModuleContext = resetModuleContext,
	vmResetBudget = function(fn: (...any) -> ...any): boolean
		local meta = getClosureMeta(fn)
		if meta then
			resetModuleContext(meta.ctx)
		end
		return meta ~= nil
	end,
	vmError = vmError,
	formatVmError = formatVmError,
	clearErrorState = clearErrorState,
	vmNext = vmNext,
	vmTraceback = function(
		threadOrMsg: (thread | string | number)?,
		messageOrLevel: (string | number)?,
		level: number?
	): string
		return tostring(formatTracebackImpl(true, threadOrMsg, messageOrLevel, level, 3))
	end,
	DEFAULT_RESOURCE_LIMITS = DEFAULT_RESOURCE_LIMITS,
	getActiveRlWrappers = getActiveRlWrappers,
	chargeMemory = chargeMemory,
	checkTableSizeForInsert = checkTableSizeForInsert,
	isHostTaintType = isHostTaintType,
	markEnvNeedsHostWrappers = markEnvNeedsHostWrappers,
	getBudgetAbortErr = getBudgetAbortErr,
	registerVmChunkPrefix = registerVmChunkPrefix,
	registerXpcall = function(vmXpcallFn: (fn: any, errHandler: any, ...any) -> (boolean, ...any))
		if registeredXpcall ~= nil then
			return
		end
		registeredXpcall = vmXpcallFn
		HOST_FUNC_NAMES[vmXpcallFn] = "xpcall"
	end,
	registerXpcallLoader = function(loader: () -> any)
		if registeredXpcallLoader == nil then
			registeredXpcallLoader = loader
		end
	end,
	registerDirectSnapshot = function(fn: (thread) -> { SnapshotFrame }?)
		registeredDirectSnapshot = fn
	end,
	registerDirectMetaExtractor = function(fn: ((...any) -> ...any) -> ClosureMeta?)
		registeredDirectMetaExtractor = fn
	end,
	registerUnwindFrames = function(unwindFn: (tstate: ThreadState, targetDepth: number, co: thread?) -> ())
		if registeredUnwindFrames == nil then
			registeredUnwindFrames = unwindFn
		end
	end,
})
