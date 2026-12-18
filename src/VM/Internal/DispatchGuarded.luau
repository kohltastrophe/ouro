--!strict
--!optimize 2
-- Guarded budget, debug-hook, and throwing-op flush helpers for the Luau VM.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local FrameRuntime = require("./FrameRuntime")
local RuntimeEnv = require("./RuntimeEnv")

type ModuleContext = RuntimeEnv.ModuleContext
type ClosureMeta = RuntimeEnv.ClosureMeta
type ThreadState = RuntimeEnv.ThreadState

local VOP_ADDK, VOP_SUBK, VOP_MULK, VOP_ADD = 3, 4, 5, 15
local VOP_ADDK_FORNLOOP, VOP_ADD_FORNLOOP, VOP_AFFINE_K, VOP_ADDK_JUMPBACK = 17, 18, 19, 20
local VOP_SUB, VOP_MUL, VOP_JUMPIFLT, VOP_JUMPIFLE = 29, 30, 32, 33
local VOP_JUMPIFNOTEQ, VOP_JUMPIFNOTLE = 35, 36
local VOP_DIV, VOP_POW, VOP_IDIV, VOP_DIVK, VOP_POWK, VOP_IDIVK, VOP_MINUS =
	RuntimeEnv.VOP.DIV,
	RuntimeEnv.VOP.POW,
	RuntimeEnv.VOP.IDIV,
	RuntimeEnv.VOP.DIVK,
	RuntimeEnv.VOP.POWK,
	RuntimeEnv.VOP.IDIVK,
	RuntimeEnv.VOP.MINUS

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local HOST_WRAPPERS = RuntimeEnv.HOST_WRAPPERS
local wrapExtractedValue, chargeMemory = RuntimeEnv.wrapExtractedValue, RuntimeEnv.chargeMemory
local checkTableSizeForInsert, markEnvNeedsHostWrappers =
	RuntimeEnv.checkTableSizeForInsert, RuntimeEnv.markEnvNeedsHostWrappers
local getInternalMetatable = RuntimeEnv.getInternalMetatable
local SAFE_INVALIDATION_KEYS, hostPcall = RuntimeEnv.SAFE_INVALIDATION_KEYS, RuntimeEnv.hostPcall
local getLineForPc, buildDebugFrameInfo = RuntimeEnv.getLineForPc, RuntimeEnv.buildDebugFrameInfo
local invalidateEnvRoot, envContexts, cleanVmEnvs =
	RuntimeEnv.invalidateEnvRoot, RuntimeEnv.envContexts, RuntimeEnv.cleanVmEnvs
local resolveGetImportSlow, resolveShadowedInstanceMethod =
	RuntimeEnv.resolveGetImportSlow, RuntimeEnv.resolveShadowedInstanceMethod
local typeofFn: (any) -> string = (typeof or type) :: any

local unwindFrames: (tstate: ThreadState, targetDepth: number, co: thread?) -> () = FrameRuntime.unwindFrames
local deliverPcallError: (tstate: ThreadState, pcallDepth: number, formatted: any) -> number =
	FrameRuntime.deliverPcallError

local function init(
	unwindFramesFn: (ThreadState, number, thread?) -> (),
	deliverPcallErrorFn: (ThreadState, number, any) -> number
)
	unwindFrames, deliverPcallError = unwindFramesFn, deliverPcallErrorFn
end

@native
local function resolveNamecall(meta: ClosureMeta, obj: any, methodName: any): any
	local ctx = meta.ctx
	if ctx.blockStringMethods and type(obj) == "string" then
		error("attempt to call missing method '" .. tostring(methodName) .. "' of string", 0)
	elseif type(obj) == "userdata" then
		local mt = getInternalMetatable(obj)
		local nc = if mt ~= nil then rawget(mt, "__namecall") else nil
		if nc ~= nil then
			return nc
		end
	end
	local resolved: any = if obj == meta.env
			and ctx.getGlobal ~= nil
			and type(methodName) == "string"
		then ctx.getGlobal(methodName, meta.env)
		else obj[methodName]
	if resolved == nil then
		error("attempt to call missing method '" .. tostring(methodName) .. "' of " .. typeofFn(obj), 0)
	elseif type(resolved) == "userdata" and typeofFn(resolved) == "Instance" then
		return resolveShadowedInstanceMethod(obj, methodName, resolved)
	end
	return wrapExtractedValue(resolved, ctx.resourceLimitWrappers)
end
@native
local function computeCheckThreshold(ctx: ModuleContext): number
	local lim = ctx.insnLimit or math.huge
	return if (ctx.timeout ~= nil or ctx.interrupt ~= nil) and ctx.nextInterrupt < lim + 1
		then ctx.nextInterrupt
		else lim + 1
end
@native
local function reloadBudget(
	ctx: ModuleContext,
	ts: ThreadState,
	d: number,
	pc: number,
	ic: number,
	chkIntr: boolean
): (number, number)
	ctx.insnCount, ts.fPc[d] = ic, pc
	if ctx.interrupted or ctx.budgetAbortErr ~= nil then
		error(ctx.budgetAbortErr or "execution interrupted", 0)
	elseif ctx.insnLimit and ic > ctx.insnLimit then
		error("instruction limit exceeded", 0)
	end
	if chkIntr and ic >= ctx.nextInterrupt then
		ctx.nextInterrupt = ic + ctx.interruptInterval
		if ctx.timeout ~= nil then
			local sc = ctx.startClock or os.clock()
			ctx.startClock = sc
			if (os.clock() - sc) > ctx.timeout then
				error("execution timeout exceeded", 0)
			end
		end
		if ctx.interrupt then
			local okIntr, intrRes = hostPcall(ctx.interrupt)
			if not okIntr or intrRes == false then
				local err: unknown = if okIntr then "execution interrupted" else intrRes
				ctx.interrupted, ctx.budgetAbortErr = true, err
				error(err, 0)
			end
		end
	end
	return ctx.insnCount, computeCheckThreshold(ctx)
end
@native
local function syncAfterExternal(
	ctx: ModuleContext,
	ts: ThreadState,
	d: number,
	pc: number,
	thr: number
): (number, number)
	local after = ctx.insnCount
	if ctx.interrupted or ctx.budgetAbortErr ~= nil or after >= thr then
		return reloadBudget(ctx, ts, d, pc, after, true)
	end
	return after, thr
end
local function runDebugHook(
	ctx: ModuleContext,
	h: any,
	line: number?,
	meta: ClosureMeta,
	d: number,
	pc: number,
	ic: number,
	thr: number
): (number, number)
	if ctx.hasLimits then
		ctx.insnCount = ic
	end
	local info = buildDebugFrameInfo(meta, d, pc)
	if line ~= nil then
		h(line, info)
	else
		h(info)
	end
	return if ctx.hasLimits then ctx.insnCount else ic, if ctx.hasLimits then computeCheckThreshold(ctx) else thr
end
local function fireOnCallHook(
	ctx: ModuleContext,
	meta: ClosureMeta,
	d: number,
	pc: number,
	ic: number,
	thr: number
): (number, number)
	if ctx.onCall then
		return runDebugHook(ctx, ctx.onCall, nil, meta, d, pc, ic, thr)
	end
	return ic, thr
end
local function fireOnLineHook(
	ctx: ModuleContext,
	ts: ThreadState,
	meta: ClosureMeta,
	d: number,
	pc: number,
	ic: number,
	thr: number
): (number, number)
	ts.fPc[d] = pc
	local line = getLineForPc(meta.proto, pc)
	if line > 0 and line ~= ts.fLastLine[d] then
		ts.fLastLine[d] = line
		if ctx.onLine then
			return runDebugHook(ctx, ctx.onLine, line, meta, d, pc, ic, thr)
		end
	end
	return ic, thr
end
@native
local function flushBeforeSlow(
	ts: ThreadState,
	d: number,
	pc: number,
	ic: number,
	bsp: number,
	thr: number
): (number, number)
	ts.fPc[d] = pc
	local ctx = ts.fMeta[d].ctx
	if ctx.hasLimits and bsp > 0 then
		ic += if pc >= bsp then (pc - bsp + 1) else 1
		ctx.insnCount = ic
		if ic >= thr then
			return reloadBudget(ctx, ts, d, pc, ic, true)
		end
	end
	return ic, thr
end
@native
local function finishSlow(
	ctx: ModuleContext,
	ts: ThreadState,
	d: number,
	pc: number,
	ic: number,
	thr: number
): (number, number)
	if ctx.hasLimits and (ctx.insnCount ~= ic or ctx.interrupted) then
		return syncAfterExternal(ctx, ts, d, pc, thr)
	end
	return ic, thr
end

@native
local function execArithSlow(
	ts: ThreadState,
	d: number,
	pc: number,
	op: number,
	lhs: any,
	rhs: any,
	ic: number,
	bsp: number,
	thr: number
): (any, number, number)
	ic, thr = flushBeforeSlow(ts, d, pc, ic, bsp, thr)
	local res: any = if op == VOP_ADDK
			or op == VOP_ADD
			or op == VOP_ADDK_FORNLOOP
			or op == VOP_ADD_FORNLOOP
			or op == VOP_ADDK_JUMPBACK
		then lhs + rhs
		elseif op == VOP_SUBK or op == VOP_SUB then lhs - rhs
		elseif op == VOP_MULK or op == VOP_MUL or op == VOP_AFFINE_K then lhs * rhs
		elseif op == VOP_DIVK or op == VOP_DIV then lhs / rhs
		elseif op == VOP_POWK or op == VOP_POW then lhs ^ rhs
		elseif op == VOP_IDIVK or op == VOP_IDIV then lhs // rhs
		elseif op == VOP_MINUS then -lhs
		else lhs % rhs
	ic, thr = finishSlow(ts.fMeta[d].ctx, ts, d, pc, ic, thr)
	return res, ic, thr
end

@native
local function execCompareSlow(
	ts: ThreadState,
	d: number,
	pc: number,
	op: number,
	lhs: any,
	rhs: any,
	ic: number,
	bsp: number,
	thr: number
): (boolean, number, number)
	ic, thr = flushBeforeSlow(ts, d, pc, ic, bsp, thr)
	local taken = if op <= 34
		then (if op == VOP_JUMPIFLT then lhs < rhs elseif op == VOP_JUMPIFLE then lhs <= rhs else lhs == rhs)
		elseif op == VOP_JUMPIFNOTEQ then lhs ~= rhs
		elseif op == VOP_JUMPIFNOTLE then not (lhs <= rhs)
		else not (lhs < rhs)
	ic, thr = finishSlow(ts.fMeta[d].ctx, ts, d, pc, ic, thr)
	return taken, ic, thr
end

@native
local function execGuardedLookup(
	ts: ThreadState,
	d: number,
	pc: number,
	isNamecall: boolean,
	obj: any,
	methodName: any,
	ic: number,
	bsp: number,
	thr: number
): (any, number, number)
	ic, thr = flushBeforeSlow(ts, d, pc, ic, bsp, thr)
	local meta = ts.fMeta[d]
	local val = if isNamecall
		then resolveNamecall(meta, obj, methodName)
		else resolveGetImportSlow(meta, meta.ctx, meta.pdata :: RuntimeEnv.PredecodedProto, pc)
	ic, thr = finishSlow(meta.ctx, ts, d, pc, ic, thr)
	return val, ic, thr
end

@native
local function execGetTableSlow(
	ts: ThreadState,
	d: number,
	pc: number,
	tbl: any,
	k: any,
	ic: number,
	bsp: number,
	thr: number
): (any, number, number)
	ic, thr = flushBeforeSlow(ts, d, pc, ic, bsp, thr)
	local meta = ts.fMeta[d]
	local ctx, curEnv = meta.ctx, meta.env
	if ctx.blockStringMethods and type(tbl) == "string" then
		error("attempt to index string with '" .. tostring(k) .. "'", 0)
	end
	local tblType = type(tbl)
	local isHostOrMmLookup = tblType ~= "table"
		or (tbl == curEnv and ctx.getGlobal ~= nil and type(k) == "string")
		or (tblType == "table" and rawget(tbl, k) == nil and getmetatable(tbl :: any) ~= nil)
	local val: unknown = if tbl == curEnv
			and ctx.getGlobal ~= nil
			and type(k) == "string"
		then ctx.getGlobal(k, curEnv)
		else tbl[k]
	ic, thr = finishSlow(ctx, ts, d, pc, ic, thr)
	if val ~= nil then
		local vt = type(val)
		if isHostOrMmLookup and (vt == "table" or vt == "userdata") then
			if not ctx.needsHostWrappers then
				ctx.needsHostWrappers = true
				RuntimeEnv.bumpPolicyEpoch(ctx)
				markEnvNeedsHostWrappers(ctx.env)
			end
		end
		if (ctx.needsHostWrappers or tbl == curEnv or isHostOrMmLookup) and (vt == "function" or vt == "table") then
			val = wrapExtractedValue(val, ctx.resourceLimitWrappers)
		end
	end
	return val, ic, thr
end

@native
local function execSetTableSlow(
	ts: ThreadState,
	d: number,
	pc: number,
	tbl: any,
	k: any,
	val: any,
	invFlag: number,
	ic: number,
	bsp: number,
	thr: number
): (number, number)
	ic, thr = flushBeforeSlow(ts, d, pc, ic, bsp, thr)
	local meta = ts.fMeta[d]
	local ctx, curEnv = meta.ctx, meta.env
	local isNewKey = type(tbl) == "table" and val ~= nil and k ~= nil and k == k and rawget(tbl, k) == nil
	local targetTbl: any = tbl
	local targetIsEnv = tbl == curEnv
	local targetHasNewKey = isNewKey
	if isNewKey and not (targetIsEnv and ctx.setGlobal ~= nil) then
		local cur: any = tbl
		for _ = 1, 100 do
			if type(cur) ~= "table" or table.isfrozen(cur) or rawget(cur, k) ~= nil then
				targetHasNewKey = false
				targetTbl = cur
				break
			end
			local mt = getInternalMetatable(cur)
			local ni = if type(mt) == "table" then rawget(mt, "__newindex") else nil
			if ni == nil then
				targetTbl = cur
				break
			elseif type(ni) == "table" then
				cur = ni
			else
				targetHasNewKey = false
				targetTbl = cur
				break
			end
		end
		targetIsEnv = targetTbl == curEnv
	end
	local chargeNewKey = ctx.maxMemoryBytes ~= nil and targetHasNewKey
	local isEnv = tbl == curEnv
	if
		targetHasNewKey
		and ctx.maxTableSize ~= nil
		and type(targetTbl) == "table"
		and (not targetIsEnv or ctx.setGlobal == nil)
		and not table.isfrozen(targetTbl)
	then
		local maxTbl = ctx.maxTableSize
		if type(k) == "number" and k > maxTbl and math.floor(k) == k then
			error("table size limit exceeded", 0)
		end
		checkTableSizeForInsert(targetTbl, if targetIsEnv then maxTbl + ctx.envInitialKeys else maxTbl, nil, 0)
	end
	if
		(invFlag > 0 or (invFlag < 0 and SAFE_INVALIDATION_KEYS[k] ~= nil))
		and (isEnv or envContexts[tbl] ~= nil or (targetTbl ~= tbl and (targetIsEnv or envContexts[targetTbl] ~= nil)))
	then
		if isEnv or envContexts[tbl] ~= nil then
			invalidateEnvRoot(if isEnv then ctx else nil, tbl, k)
		end
		if targetTbl ~= tbl and (targetIsEnv or envContexts[targetTbl] ~= nil) then
			invalidateEnvRoot(if targetIsEnv then ctx else nil, targetTbl, k)
		end
	end
	local valType = type(val)
	if valType == "function" or valType == "table" or valType == "userdata" then
		local trackedTbl: any = if isEnv
				or envContexts[tbl] ~= nil
				or cleanVmEnvs[tbl]
			then tbl
			elseif
				targetTbl ~= tbl and (targetIsEnv or envContexts[targetTbl] ~= nil or cleanVmEnvs[targetTbl])
			then targetTbl
			else nil
		if trackedTbl ~= nil then
			cleanVmEnvs[trackedTbl] = nil
			if valType == "userdata" or HOST_WRAPPERS[val] ~= nil or ctx.needsHostWrappers then
				if not ctx.needsHostWrappers then
					ctx.needsHostWrappers = true
					RuntimeEnv.bumpPolicyEpoch(ctx)
				end
				markEnvNeedsHostWrappers(trackedTbl)
			elseif trackedTbl ~= curEnv then
				markEnvNeedsHostWrappers(trackedTbl)
			end
		end
	end
	if isEnv and ctx.setGlobal ~= nil and type(k) == "string" then
		ctx.setGlobal(k, val, curEnv)
	else
		tbl[k] = val
	end
	ic, thr = finishSlow(ctx, ts, d, pc, ic, thr)
	if chargeNewKey then
		chargeMemory(ctx, 32)
	end
	return ic, thr
end

@native
local function tryInVmPcallError(
	ts: ThreadState,
	entryDepth: number,
	d: number,
	pc: number,
	a: number,
	b: number,
	ic: number
): number
	local meta = ts.fMeta[d]
	local ctx, pcallDepth, stack = meta.ctx, ts.pcallDepth, ts.fStack[d]
	if
		pcallDepth <= entryDepth
		or ts.xpcallCaptureDepth ~= 0
		or ctx.hasDebugHooks
		or ctx.interrupted
		or ctx.budgetAbortErr ~= nil
		or not ts.fIsPcall[pcallDepth]
	then
		return 0
	end
	local realCallerDepth, callArgs = pcallDepth - 1, if b == 0 then (ts.fTop[d] - (a + 1)) else (b - 1)
	local rawLvl = if callArgs >= 2 then stack[a + 2] else 1
	local realMeta = if realCallerDepth >= 1 and not ts.fIsCFrame[realCallerDepth]
		then ts.fMeta[realCallerDepth]
		else nil
	if
		realMeta == nil
		or (ctx.isGuarded and realMeta.ctx ~= ctx)
		or (not ctx.isGuarded and realMeta.ctx.isGuarded)
		or callArgs > 2
		or not (callArgs < 2 or rawLvl == nil or rawLvl == 0 or rawLvl == 1)
	then
		return 0
	end
	ts.fPc[d] = pc
	if ctx.hasLimits then
		ctx.insnCount = ic
	end
	local msg = if callArgs >= 1 then stack[a + 1] else nil
	local formatted: any = msg
	if (type(msg) == "string" or type(msg) == "number") and rawLvl ~= 0 then
		local msgStr, maxStr = if type(msg) == "string" then msg :: string else tostring(msg), ctx.maxStringLength
		local line = getLineForPc(meta.proto, pc)
		formatted = if line > 0 then string.format("%s:%d: %s", ctx.shortSrc, line, msgStr) else msgStr
		if maxStr ~= nil and (#msgStr > maxStr or #formatted > math.max(maxStr, 128)) then
			error("string length limit exceeded", 0)
		elseif ctx.maxMemoryBytes ~= nil and #formatted > 0 then
			chargeMemory(ctx, #formatted)
		end
	end
	unwindFrames(ts, pcallDepth, ts.thread)
	return deliverPcallError(ts, pcallDepth, formatted)
end

return table.freeze({
	init = init,
	resolveNamecall = resolveNamecall,
	computeCheckThreshold = computeCheckThreshold,
	reloadBudget = reloadBudget,
	syncAfterExternal = syncAfterExternal,
	fireOnCallHook = fireOnCallHook,
	fireOnLineHook = fireOnLineHook,
	flushBeforeSlow = flushBeforeSlow,
	execArithSlow = execArithSlow,
	execCompareSlow = execCompareSlow,
	execGuardedLookup = execGuardedLookup,
	execGetTableSlow = execGetTableSlow,
	execSetTableSlow = execSetTableSlow,
	tryInVmPcallError = tryInVmPcallError,
})
