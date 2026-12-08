--!strict
-- Unified @native register-VM dispatch, flat frame pooling, and invocation lifecycle.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeDefs = require("../BytecodeDefs")
local DispatchGuarded = require("./DispatchGuarded")
local Fastcalls = require("./Fastcalls")
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../Types")
local Verifier = require("./Verifier")

type Proto = Types.Proto
type LoadOptions = Types.LoadOptions
type Upval = RuntimeEnv.Upval
type PredecodedProto = RuntimeEnv.PredecodedProto
type SnapshotFrame = RuntimeEnv.SnapshotFrame
type ModuleContext = RuntimeEnv.ModuleContext
type ClosureMeta = RuntimeEnv.ClosureMeta
type ThreadState = RuntimeEnv.ThreadState

local VOP_MOVE, VOP_LOADN, VOP_LOADK, VOP_SUBK, VOP_MULK, VOP_GETTABLEKS = 0, 1, 2, 4, 5, 8
local VOP_CALL, VOP_NAMECALL_CALL, VOP_GETTABLEKS_CALL, VOP_RETURN = 10, 11, 12, 14
local VOP_LOADN_JUMPIFCMP, VOP_ADDK_FORNLOOP, VOP_ADD_FORNLOOP, VOP_AFFINE_K, VOP_ADDK_JUMPBACK = 16, 17, 18, 19, 20
local VOP_JUMPIFNOT, VOP_JUMPIF, VOP_JUMPBACK, VOP_GETIMPORT, VOP_GETTABLE = 22, 23, 25, 26, 27
local VOP_SUB, VOP_MUL, VOP_JUMPIFLT, VOP_JUMPIFLE, VOP_JUMPIFNOTEQ, VOP_JUMPIFNOTLE = 29, 30, 32, 33, 35, 36
local VOP_SETTABLE, VOP_GETUPVAL, VOP_GETGLOBAL, VOP_SETGLOBAL = 38, 40, 42, 43
local VOP_FASTCALL1, VOP_FASTCALL2, VOP_FASTCALL2K, VOP_FASTCALL3 = 45, 46, 47, 48
local VOP_NEWCLOSURE, VOP_DUPCLOSURE, VOP_CLOSEUPVALS, VOP_DUPTABLE, VOP_NEWTABLE = 50, 51, 52, 54, 55
local VOP_SETLIST, VOP_FORNPREP, VOP_FORGPREP, VOP_FASTPCALL, VOP_LOADNIL, VOP_LOADB = 56, 57, 58, 59, 60, 61
local VOP_DIV, VOP_POW, VOP_IDIV, VOP_DIVK, VOP_IDIVK = 62, 63, 64, 65, 67
local VOP_AND, VOP_OR, VOP_ANDK, VOP_ORK, VOP_NOT, VOP_MINUS, VOP_LENGTH, VOP_CONCAT = 68, 69, 70, 71, 72, 73, 74, 75
local VOP_JUMPXEQKNIL, VOP_JUMPXEQKS, VOP_FORGPREP_INEXT, VOP_FORGPREP_NEXT, VOP_GETVARARGS = 77, 80, 81, 82, 83
local VOP_LOADKX, VOP_JUMPX, VOP_SUBRK, VOP_DIVRK, VOP_GETUDATAKS, VOP_SETUDATAKS = 84, 85, 86, 87, 88, 89
local VOP_NAMECALLUDATA, VOP_CMPPROTO, VOP_COVERAGE, VOP_BREAK, VOP_CAPTURE, VOP_NOP = 90, 91, 92, 93, 94, 95
local VOP_FORNLOOP_SLOW = RuntimeEnv.VOP.FORNLOOP_SLOW

local LBF_MATH_ABS, LBF_MATH_CEIL, LBF_MATH_COS, LBF_MATH_FLOOR = 2, 7, 9, 12
local LBF_MATH_MAX, LBF_MATH_MIN, LBF_MATH_SIN, LBF_MATH_SQRT = 18, 19, 24, 25
local LBF_BIT32_BAND, LBF_BIT32_BOR, LBF_BIT32_BXOR, LBF_BIT32_LSHIFT, LBF_BIT32_RSHIFT = 29, 31, 32, 36, 39
local LBF_TYPE, LBF_STRING_BYTE, LBF_STRING_LEN, LBF_STRING_SUB = 40, 41, 43, 45
local LBF_SELECT_VARARG, LBF_SETMETATABLE, LBF_TOSTRING, LCT_VAL, LCT_REF = 57, 61, 63, 0, 1

do
	local VOP, B, C = RuntimeEnv.VOP, BytecodeDefs.Builtins, BytecodeDefs.Captures
	assert(
		VOP.MOVE == VOP_MOVE
			and VOP.GETTABLEN == 28
			and VOP.SETTABLE == VOP_SETTABLE
			and VOP.NOP == VOP_NOP
			and B.LBF_STRING_SUB == LBF_STRING_SUB
			and B.LBF_SELECT_VARARG == LBF_SELECT_VARARG
			and B.LBF_SETMETATABLE == LBF_SETMETATABLE
			and B.LBF_TOSTRING == LBF_TOSTRING
			and C.LCT_REF == LCT_REF,
		"Dispatch constant mismatch"
	)
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
	RuntimeEnv.registerVmChunkPrefix(Fastcalls.chunkPrefix)
end

local typeofFn: (any) -> string = (typeof or type) :: any
local closureMeta, findNearestLuaFrame = RuntimeEnv.closureMeta, RuntimeEnv.findNearestLuaFrame
local wrapExtractedValue, chargeMemory, getBudgetAbortErr =
	RuntimeEnv.wrapExtractedValue, RuntimeEnv.chargeMemory, RuntimeEnv.getBudgetAbortErr
local hostError, hostPcall, hostXpcall = RuntimeEnv.hostError, RuntimeEnv.hostPcall, RuntimeEnv.hostXpcall
local inext, execFastcallOp = Fastcalls.inext, Fastcalls.execFastcallOp
local addActiveCall, lockedMetaMap, HOST_WRAPPERS, envContexts, cleanVmEnvs =
	RuntimeEnv.addActiveCall,
	RuntimeEnv.lockedMetaMap,
	RuntimeEnv.HOST_WRAPPERS,
	RuntimeEnv.envContexts,
	RuntimeEnv.cleanVmEnvs
local invalidateEnvAll, formatVmError, markEnvNeedsHostWrappers =
	RuntimeEnv.invalidateEnvAll, RuntimeEnv.formatVmError, RuntimeEnv.markEnvNeedsHostWrappers
local resolveShadowedInstanceMethod, clearErrorState, cloneDuptableSeed =
	RuntimeEnv.resolveShadowedInstanceMethod, RuntimeEnv.clearErrorState, Verifier.cloneDuptableSeed
local computeCheckThreshold, reloadBudget, syncAfterExternal =
	DispatchGuarded.computeCheckThreshold, DispatchGuarded.reloadBudget, DispatchGuarded.syncAfterExternal
local fireOnCallHook, fireOnLineHook, flushBeforeSlow =
	DispatchGuarded.fireOnCallHook, DispatchGuarded.fireOnLineHook, DispatchGuarded.flushBeforeSlow
local execArithSlow, execCompareSlow, execGuardedLookup, execGetTableSlow, execSetTableSlow, tryInVmPcallError =
	DispatchGuarded.execArithSlow,
	DispatchGuarded.execCompareSlow,
	DispatchGuarded.execGuardedLookup,
	DispatchGuarded.execGetTableSlow,
	DispatchGuarded.execSetTableSlow,
	DispatchGuarded.tryInVmPcallError

local function throwMissingMethod(obj: any, methodName: any): never
	error("attempt to call missing method '" .. tostring(methodName) .. "' of " .. typeofFn(obj), 0)
end

local EMPTY_UPVALS: { Upval } = table.freeze({}) :: any
local EMPTY_VARARGS = table.freeze({}) :: { any }
local MAX_ACTIVE_STACK_SLOTS = 1_000_000

local function stackOverflowMsg(ctx: ModuleContext): string
	return if ctx.callLimit ~= nil then "call stack overflow" else "stack overflow"
end
@native
local function checkCallLimit(tstate: ThreadState, ctx: ModuleContext, newDepth: number, allowEntry0: boolean?): boolean
	local limitBound = ctx.effectiveCallLimit + tstate.callLimitHeadroom
	if ctx.callLimit ~= nil then
		return (if allowEntry0 then (newDepth > 1 and newDepth > limitBound) else newDepth > limitBound)
			or (ctx.activeCallCount >= limitBound and RuntimeEnv.getActiveCalls(ctx) >= limitBound)
	end
	return (not allowEntry0 or newDepth > 1) and newDepth >= limitBound
end
local function getPredecoded(ctx: ModuleContext, proto: Proto): PredecodedProto
	local idx = proto.id + 1
	local pdata = ctx.predecoded[idx]
	if not pdata then
		local tmpl = ctx.templates[idx] or Verifier.predecodeProtoTemplate(proto)
		ctx.templates[idx] = tmpl
		pdata = Verifier.instantiatePredecoded(tmpl, proto, ctx.env, ctx.safeRootsMask)
		ctx.predecoded[idx] = pdata
	end
	return pdata
end
@native
local function getOpenUpval(tstate: ThreadState, depth: number, reg: number): Upval
	local regs, objs, count = tstate.fOpenUvRegs[depth], tstate.fOpenUvObjs[depth], tstate.fOpenUvCount[depth] or 0
	for i = 1, count do
		if (regs :: { number })[i] == reg then
			return (objs :: { Upval })[i]
		end
	end
	if regs == nil then
		regs, objs = table.create(4) :: { number }, table.create(4) :: { Upval }
		tstate.fOpenUvRegs[depth], tstate.fOpenUvObjs[depth] = regs, objs
	end
	local created: Upval = { tstate.fStack[depth], reg, false }
	count += 1
	(regs :: { number })[count], (objs :: { Upval })[count] = reg, created
	tstate.fOpenUvCount[depth], tstate.fHasOpenUv[depth] = count, true
	return created
end

@native
local function closeUpvals(tstate: ThreadState, depth: number, fromReg: number)
	local count = tstate.fOpenUvCount[depth] or 0
	if count == 0 then
		tstate.fHasOpenUv[depth] = false
		return
	end
	local regs, objs, stack =
		tstate.fOpenUvRegs[depth] :: { number }, tstate.fOpenUvObjs[depth] :: { Upval }, tstate.fStack[depth]
	local i = 1
	while i <= count do
		if regs[i] >= fromReg then
			local uv = objs[i]
			uv[3], uv[1], uv[2] = stack[regs[i]], uv, 3
			if i ~= count then
				regs[i], objs[i] = regs[count], objs[count]
			end
			objs[count] = nil :: any
			count -= 1
		else
			i += 1
		end
	end
	tstate.fOpenUvCount[depth], tstate.fHasOpenUv[depth] = count, count > 0
end

local invokeClosure: (meta: ClosureMeta, ...any) -> ...any
local unwindFrames: (tstate: ThreadState, targetDepth: number, co: thread?) -> ()

@native
local function instantiateClosure(
	ctx: ModuleContext,
	proto: Proto,
	upvals: { Upval },
	env: { [any]: any }
): (...any) -> ...any
	local meta: ClosureMeta = {
		ctx = ctx,
		proto = proto,
		pdata = ctx.predecoded[proto.id + 1] or getPredecoded(ctx, proto),
		upvals = upvals,
		env = env,
		closure = nil,
	}
	local function fn(...: any): ...any
		return invokeClosure(meta, ...)
	end
	meta.closure, closureMeta[fn] = fn, meta
	return fn
end

@native
local function spawnChildClosure(
	tstate: ThreadState,
	depth: number,
	pc: number,
	a: number,
	childFid: number,
	isDupClosure: boolean?
): number
	local meta = tstate.fMeta[depth]
	local ctx, stack, upvals, pdata = meta.ctx, tstate.fStack[depth], meta.upvals, meta.pdata :: PredecodedProto
	local argA, argB, childProto = pdata.argA, pdata.argB, ctx.protos[childFid + 1]
	local nups = childProto.nups
	local cachedFn = if isDupClosure
			and meta.env == ctx.env
			and ctx.dupClosureCache
		then ctx.dupClosureCache[childFid]
		else nil
	if cachedFn ~= nil then
		local kclMeta = if nups > 0 then closureMeta[cachedFn] else nil
		local ok = nups == 0 or (kclMeta ~= nil and kclMeta.env == meta.env)
		if ok and kclMeta ~= nil then
			local kclUpvals = kclMeta.upvals
			for ui = 1, nups do
				local capType, capReg, prevU = argA[pc + ui], argB[pc + ui], kclUpvals[ui]
				if capType == LCT_VAL then
					ok = prevU[4] == true and rawequal(prevU[3], if capReg == a then cachedFn else stack[capReg])
				else
					local uv = upvals[capReg]
					ok = prevU == uv or (prevU[4] == true and uv[4] == true and rawequal(prevU[3], uv[3]))
				end
				if not ok then
					break
				end
			end
		end
		if ok then
			stack[a] = cachedFn
			return pc + 1 + nups
		end
	end
	if ctx.maxMemoryBytes ~= nil then
		tstate.fPc[depth] = pc
		chargeMemory(ctx, 64 + nups * 16)
	end
	local childUpvals: { Upval } = if nups == 0 then EMPTY_UPVALS else table.create(nups) :: { Upval }
	local newFn = instantiateClosure(ctx, childProto, childUpvals, meta.env)
	stack[a] = newFn
	for ui = 1, nups do
		local capType, capReg = argA[pc + ui], argB[pc + ui]
		if capType == LCT_VAL then
			local u: Upval = { false, 3, stack[capReg], true }
			u[1], childUpvals[ui] = u, u
		else
			childUpvals[ui] = if capType == LCT_REF then getOpenUpval(tstate, depth, capReg) else upvals[capReg]
		end
	end
	if isDupClosure and meta.env == ctx.env then
		local cache = ctx.dupClosureCache or {}
		ctx.dupClosureCache = cache
		cache[childFid] = cache[childFid] or newFn
	end
	return pc + 1 + nups
end

@native
local function pushCFrame(tstate: ThreadState, fn: any, cName: string?): number
	local d = tstate.depth + 1
	tstate.depth = d
	tstate.fIsCFrame[d], tstate.fIsPcall[d], tstate.fCFunc[d], tstate.fCName[d] = true, false, fn, cName or false
	tstate.fMeta[d], tstate.fClosure[d], tstate.fOpenUvCount[d], tstate.fHasOpenUv[d], tstate.fPc[d] =
		nil :: any, nil, 0, false, 0
	tstate.fSavedPcallDepth[d], tstate.fSavedXpcallDepth[d], tstate.fSavedXpcallSnap[d], tstate.fSavedXpcallIns[d] =
		nil, nil, nil, nil
	return d
end
@native
local function popCFrame(tstate: ThreadState, targetDepth: number, cDepth: number)
	if tstate.fIsPcall[cDepth] then
		tstate.pcallDepth, tstate.fSavedPcallDepth[cDepth] = tstate.fSavedPcallDepth[cDepth] or 0, nil
	end
	tstate.fIsCFrame[cDepth], tstate.fIsPcall[cDepth], tstate.fCFunc[cDepth], tstate.fCName[cDepth] =
		false, false, false, false
	tstate.fSavedXpcallDepth[cDepth], tstate.fSavedXpcallSnap[cDepth], tstate.fSavedXpcallIns[cDepth] = nil, nil, nil
	tstate.depth = targetDepth
end
@native
local function callFixed(fn: any, stack: { [number]: any }, a: number, callArgs: number): (any, any, any)
	if callArgs == 0 then
		return fn()
	elseif callArgs == 1 then
		return fn(stack[a + 1])
	elseif callArgs == 2 then
		return fn(stack[a + 1], stack[a + 2])
	elseif callArgs == 3 then
		return fn(stack[a + 1], stack[a + 2], stack[a + 3])
	end
	return fn(table.unpack(stack, a + 1, a + callArgs))
end
@native
local function wrapVal(ctx: ModuleContext, v: any, wr: { [unknown]: unknown }?, markTable: boolean): any
	local t = type(v)
	if t == "function" or t == "table" then
		if markTable and t == "table" and not ctx.needsHostWrappers then
			ctx.needsHostWrappers = true
			markEnvNeedsHostWrappers(ctx.env)
		end
		return wrapExtractedValue(v, wr)
	elseif markTable and t == "userdata" and not ctx.needsHostWrappers then
		ctx.needsHostWrappers = true
		markEnvNeedsHostWrappers(ctx.env)
	end
	return v
end
@native
local function storeCallResults(
	tstate: ThreadState,
	depth: number,
	stack: { [number]: any },
	a: number,
	nresults: number,
	wr: { [unknown]: unknown }?,
	markTable: boolean,
	...: any
)
	local ctx = tstate.fMeta[depth].ctx
	if nresults == 0 then
		return
	elseif nresults == 1 then
		stack[a] = wrapVal(ctx, (...), wr, markTable)
		return
	end
	local rets = table.pack(...)
	local cnt = if nresults < 0 then rets.n else nresults
	if nresults < 0 then
		if tstate.activeStackSlots + cnt > MAX_ACTIVE_STACK_SLOTS then
			error("too many results to unpack", 0)
		end
		tstate.fTop[depth] = a + cnt
	end
	for i = 1, cnt do
		stack[a + i - 1] = wrapVal(ctx, rets[i], wr, markTable)
	end
end
@native
local function execCall(tstate: ThreadState, depth: number, a: number, b: number, nresults: number)
	local stack, ctx = tstate.fStack[depth], tstate.fMeta[depth].ctx
	local callArgs, wr = if b == 0 then (tstate.fTop[depth] - (a + 1)) else (b - 1), ctx.resourceLimitWrappers
	local rawFn, savedDepth = stack[a], tstate.depth
	local fn = if ctx.needsHostWrappers and rawFn ~= nil then wrapExtractedValue(rawFn, wr) else rawFn
	if checkCallLimit(tstate, ctx, savedDepth + 1) then
		error(stackOverflowMsg(ctx), 0)
	end
	local outerCd = pushCFrame(tstate, fn, if fn == hostPcall then "pcall" else nil)
	if fn == hostPcall then
		if callArgs > 7998 then
			popCFrame(tstate, savedDepth, outerCd)
			error("too many results to unpack", 0)
		end
		local prevCap, prevSnap, prevIns =
			tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth
		tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth = 0, nil, 0
		if callArgs == 0 then
			local okNoArg, errNoArg = hostPcall()
			tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth =
				prevCap, prevSnap, prevIns
			storeCallResults(tstate, depth, stack, a, nresults, wr, false, okNoArg, errNoArg)
		else
			local argFn = wrapExtractedValue(stack[a + 1], wr)
			local argMeta = if type(argFn) == "function" then closureMeta[argFn] else nil
			local innerCd = if type(argFn) == "function" and argMeta == nil then pushCFrame(tstate, argFn, nil) else 0
			local callOk, packedOrErr = hostPcall(function()
				return table.pack(hostPcall(argFn, table.unpack(stack, a + 2, a + callArgs)))
			end)
			if innerCd > 0 then
				popCFrame(tstate, savedDepth + 1, innerCd)
			end
			tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth =
				prevCap, prevSnap, prevIns
			local pcallRes: { [number]: any, n: number } = packedOrErr
			local abortErr = if callOk and not pcallRes[1] then getBudgetAbortErr(ctx) else nil
			if not callOk or abortErr ~= nil then
				popCFrame(tstate, savedDepth, outerCd)
				if abortErr ~= nil then
					clearErrorState()
				end
				error(if not callOk then packedOrErr else abortErr, 0)
			end
			storeCallResults(
				tstate,
				depth,
				stack,
				a,
				nresults,
				wr,
				argMeta == nil,
				table.unpack(pcallRes, 1, pcallRes.n)
			)
		end
	elseif nresults == 0 then
		callFixed(fn, stack, a, callArgs)
	elseif nresults == 1 then
		stack[a] = wrapVal(ctx, (callFixed(fn, stack, a, callArgs)), wr, true)
	elseif nresults == 2 then
		local r1, r2 = callFixed(fn, stack, a, callArgs)
		stack[a], stack[a + 1] = wrapVal(ctx, r1, wr, true), wrapVal(ctx, r2, wr, true)
	else
		storeCallResults(tstate, depth, stack, a, nresults, wr, true, fn(table.unpack(stack, a + 1, a + callArgs)))
	end
	popCFrame(tstate, savedDepth, outerCd)
	clearErrorState()
end

@native
local function execForGLoopSlow(
	tstate: ThreadState,
	depth: number,
	pc: number,
	a: number,
	nvars: number,
	targetPc: number
): number
	local ctx = tstate.fMeta[depth].ctx
	local stack, wr = tstate.fStack[depth], ctx.resourceLimitWrappers
	local gen, tbl, idx = stack[a], stack[a + 1], stack[a + 2]
	if (gen == RuntimeEnv.hostNext or gen == RuntimeEnv.vmNext) and nvars <= 2 and type(tbl) == "table" then
		local k1, v2 = RuntimeEnv.hostNext(tbl, idx)
		if k1 ~= nil then
			stack[a + 3], stack[a + 2] = wrapExtractedValue(k1, wr), k1
			if nvars == 2 then
				stack[a + 4] = wrapExtractedValue(v2, wr)
			end
			return targetPc
		end
		stack[a + 3] = nil
		return pc + 2
	end
	gen = wrapExtractedValue(gen, wr)
	local isHostGen = type(gen) ~= "function" or closureMeta[gen] == nil
	local function maybeWrap(v: any): any
		return if isHostGen then wrapVal(ctx, v, wr, true) else v
	end
	if nvars <= 2 then
		local v1, v2 = gen(tbl, idx)
		stack[a + 3] = maybeWrap(v1)
		if nvars == 2 then
			stack[a + 4] = maybeWrap(v2)
		end
	else
		local rets = table.pack(gen(tbl, idx))
		for i = 1, nvars do
			stack[a + 2 + i] = maybeWrap(rets[i])
		end
	end
	if stack[a + 3] ~= nil then
		stack[a + 2] = stack[a + 3]
		return targetPc
	end
	return pc + 2
end

@native
local function execForGPrep(tstate: ThreadState, depth: number, op: number, a: number, targetPc: number): number
	local stack = tstate.fStack[depth]
	local gen: any = stack[a]
	if op == VOP_FORGPREP then
		if type(gen) ~= "function" then
			local tgen = type(gen)
			local mt = if tgen == "table" or tgen == "userdata" then RuntimeEnv.getInternalMetatable(gen) else nil
			local iterMm: any = if mt ~= nil then rawget(mt, "__iter") else nil
			if iterMm ~= nil then
				local ctx = tstate.fMeta[depth].ctx
				local wr = ctx.resourceLimitWrappers
				tstate.nonYieldableDepth += 1
				local okIter, g, s, initIdx = hostPcall(wrapExtractedValue(iterMm, wr), gen)
				tstate.nonYieldableDepth -= 1
				if not okIter then
					error(g, 0)
				end
				local isHostIter = type(iterMm) ~= "function" or closureMeta[iterMm] == nil
				stack[a], stack[a + 1], stack[a + 2] =
					wrapVal(ctx, g, wr, isHostIter),
					wrapVal(ctx, s, wr, isHostIter),
					wrapVal(ctx, initIdx, wr, isHostIter)
				if g == nil then
					error("attempt to call a nil value", 0)
				end
			elseif tgen == "table" and not (mt ~= nil and rawget(mt, "__call") ~= nil) then
				stack[a + 1], stack[a], stack[a + 2] = gen, RuntimeEnv.vmNext, nil
			elseif
				not (mt ~= nil and rawget(mt, "__call") ~= nil)
				and not (tgen == "userdata" and getmetatable(gen) ~= nil and mt == nil)
			then
				error("attempt to iterate over a " .. typeofFn(gen) .. " value", 0)
			end
		end
	elseif
		op == VOP_FORGPREP_INEXT
		and bit32.btest(tstate.fMeta[depth].ctx.safeRootsMask, RuntimeEnv.ROOT_BIT_IPAIRS)
		and gen == Fastcalls.hostInext
		and type(stack[a + 1]) == "table"
		and stack[a + 2] == 0
	then
		stack[a] = inext
	elseif type(gen) ~= "function" then
		error("attempt to iterate over a " .. typeofFn(gen) .. " value", 0)
	end
	return targetPc
end

@native
local function execConcat(
	stack: { [number]: any },
	a: number,
	b: number,
	c: number,
	maxStrLen: number?,
	ctx: ModuleContext?
)
	local count = c - b + 1
	local maxMem = if ctx ~= nil then ctx.maxMemoryBytes else nil
	if count >= 3 or maxStrLen ~= nil then
		local allFast, totalLen = true, 0
		for i = b, c do
			local v = stack[i]
			local vt = type(v)
			if vt == "string" or vt == "number" then
				totalLen += if vt == "string" then #(v :: string) else #tostring(v)
			else
				allFast = false
				break
			end
		end
		if allFast then
			if maxStrLen ~= nil and totalLen > maxStrLen then
				error("string length limit exceeded", 0)
			elseif count >= 3 then
				if maxMem ~= nil then
					chargeMemory(ctx :: ModuleContext, totalLen)
				end
				stack[a] = table.concat(stack :: { any }, "", b, c)
				return
			end
		end
	end
	local acc = stack[c]
	for i = c - 1, b, -1 do
		local lhs = stack[i]
		local preCharged = false
		if maxStrLen ~= nil or maxMem ~= nil then
			local lt, rt = type(lhs), type(acc)
			if (lt == "string" or lt == "number") and (rt == "string" or rt == "number") then
				local pairLen = (if lt == "string" then #(lhs :: string) else #tostring(lhs))
					+ (if rt == "string" then #(acc :: string) else #tostring(acc))
				if maxStrLen ~= nil and pairLen > maxStrLen then
					error("string length limit exceeded", 0)
				elseif maxMem ~= nil then
					chargeMemory(ctx :: ModuleContext, pairLen)
					preCharged = true
				end
			end
		end
		acc = lhs .. acc
		if type(acc) == "string" then
			local accLen = #(acc :: string)
			if maxStrLen ~= nil and accLen > maxStrLen then
				error("string length limit exceeded", 0)
			elseif not preCharged and maxMem ~= nil then
				chargeMemory(ctx :: ModuleContext, accLen)
			end
		end
	end
	stack[a] = acc
end

@native
local function resolveNamecall(meta: ClosureMeta, obj: any, methodName: any): any
	local ctx = meta.ctx
	if ctx.blockStringMethods and type(obj) == "string" then
		error("attempt to call missing method '" .. tostring(methodName) .. "' of string", 0)
	elseif type(obj) == "userdata" then
		local mt = RuntimeEnv.getInternalMetatable(obj)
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
local function stepColdOpcode(tstate: ThreadState, depth: number, pc: number, op: number, a: number): number
	local stack, meta = tstate.fStack[depth], tstate.fMeta[depth]
	local ctx, pdata = meta.ctx, meta.pdata :: PredecodedProto
	local auxVal = pdata.auxVal

	if op == VOP_CONCAT then
		execConcat(stack, a, pdata.argB[pc], pdata.argC[pc], ctx.maxStringLength, ctx)
		return pc + 1
	elseif op == VOP_FORGPREP_INEXT or op == VOP_FORGPREP_NEXT or op == VOP_FORGPREP then
		return execForGPrep(tstate, depth, op, a, pdata.argD[pc])
	elseif op == VOP_FORNPREP then
		local idx, limit, step = tonumber(stack[a + 2]), tonumber(stack[a]), tonumber(stack[a + 1])
		if not idx then
			error("invalid 'for' initial value (number expected, got " .. typeofFn(stack[a + 2]) .. ")", 0)
		elseif not limit then
			error("invalid 'for' limit (number expected, got " .. typeofFn(stack[a]) .. ")", 0)
		elseif not step then
			error("invalid 'for' step (number expected, got " .. typeofFn(stack[a + 1]) .. ")", 0)
		end
		stack[a], stack[a + 1], stack[a + 2] = limit, step, idx
		return if if step > 0 then idx <= limit else limit <= idx then pc + 1 else pdata.argD[pc]
	elseif op == VOP_FORNLOOP_SLOW then
		local lim, step, cur = stack[a], stack[a + 1], stack[a + 2]
		local idx = cur + step
		stack[a + 2] = idx
		return if if step > 0 then idx <= lim else lim <= idx then pdata.argD[pc] else pc + 1
	elseif op == VOP_DUPTABLE then
		local tc = pdata.kValues[pdata.argD[pc]]
		local kLen = if type(tc) == "table" then (tc :: { length: number }).length else 0
		if ctx.maxTableSize ~= nil and kLen > ctx.maxTableSize then
			error("table size limit exceeded", 0)
		elseif ctx.maxMemoryBytes ~= nil then
			chargeMemory(ctx, kLen * 32 + 64)
		end
		stack[a] = table.clone(auxVal[pc])
		return pc + 1
	elseif op == VOP_NEWTABLE then
		local alloc, bRaw = pdata.argD[pc], pdata.argB[pc] - 1
		local hashSize = if bRaw > 0 then bit32.lshift(1, bRaw - 1) else 0
		if ctx.maxTableSize ~= nil then
			local rawAux = pdata.code[pc + 1] or 0
			if rawAux > ctx.maxTableSize or hashSize > ctx.maxTableSize or rawAux + hashSize > ctx.maxTableSize then
				error("table size limit exceeded", 0)
			end
		end
		if ctx.maxMemoryBytes ~= nil then
			chargeMemory(ctx, (alloc + hashSize) * 16 + 64)
		end
		stack[a] = if alloc > 0 then table.create(alloc) elseif bRaw > 0 then cloneDuptableSeed(hashSize) else {}
		return pc + 2
	elseif op == VOP_NAMECALLUDATA then
		local obj = stack[pdata.argB[pc]]
		stack[a + 1], stack[a] = obj, resolveNamecall(meta, obj, auxVal[pc])
		return pc + 2
	elseif op == VOP_SETLIST then
		local bBase, cRaw, aux = pdata.argB[pc], pdata.argC[pc], pdata.argD[pc]
		local cnt = if cRaw == 0 then (tstate.fTop[depth] - bBase) else (cRaw - 1)
		local tbl = stack[a]
		if cnt > 0 then
			if ctx.maxTableSize ~= nil then
				local maxTbl = ctx.maxTableSize
				if cnt > maxTbl or (aux + cnt - 1) > maxTbl then
					error("table size limit exceeded", 0)
				end
				local nonNil = 0
				for i = 0, cnt - 1 do
					if stack[bBase + i] ~= nil then
						nonNil += 1
					end
				end
				if nonNil > 0 then
					local existing = 0
					for k in next, tbl do
						if not (type(k) == "number" and k >= aux and k < aux + cnt and math.floor(k) == k) then
							existing += 1
							if existing + nonNil > maxTbl then
								error("table size limit exceeded", 0)
							end
						end
					end
				end
			end
			if ctx.maxMemoryBytes ~= nil then
				chargeMemory(ctx, cnt * 16)
			end
		end
		for i = 0, cnt - 1 do
			tbl[aux + i] = stack[bBase + i]
		end
		return pc + 2
	elseif op >= VOP_DIV and op <= VOP_IDIVK then
		local lhs, rhs = stack[pdata.argB[pc]], if op <= VOP_IDIV then stack[pdata.argC[pc]] else auxVal[pc]
		stack[a] = if op == VOP_DIV or op == VOP_DIVK
			then lhs / rhs
			elseif op == VOP_IDIV or op == VOP_IDIVK then lhs // rhs
			elseif op == VOP_POW then lhs ^ rhs
			elseif rhs == 0.5 and type(lhs) == "number" then math.sqrt(lhs)
			else lhs ^ rhs
		return pc + 1
	elseif op >= VOP_AND and op <= VOP_ORK then
		local lhs, rhs = stack[pdata.argB[pc]], if op <= VOP_OR then stack[pdata.argC[pc]] else auxVal[pc]
		stack[a] = if op == VOP_AND or op == VOP_ANDK then (lhs and rhs) else (lhs or rhs)
		return pc + 1
	elseif op == VOP_NOT or op == VOP_MINUS or op == VOP_LENGTH then
		local v = stack[pdata.argB[pc]]
		stack[a] = if op == VOP_NOT then not v elseif op == VOP_MINUS then -v else #v
		return pc + 1
	elseif op >= VOP_JUMPXEQKNIL and op <= VOP_JUMPXEQKS then
		local taken = (if op == VOP_JUMPXEQKNIL then stack[a] == nil else stack[a] == auxVal[pc])
			~= (pdata.argC[pc] ~= 0)
		return if taken then pdata.argD[pc] else pc + 2
	elseif op == VOP_LOADKX then
		stack[a] = auxVal[pc]
		return pc + 2
	elseif op == VOP_JUMPX then
		return pdata.argD[pc]
	elseif op == VOP_SUBRK or op == VOP_DIVRK then
		local rhs = stack[pdata.argC[pc]]
		stack[a] = if op == VOP_SUBRK then auxVal[pc] - rhs else auxVal[pc] / rhs
		return pc + 1
	elseif op == VOP_GETUDATAKS or op == VOP_SETUDATAKS then
		if op == VOP_GETUDATAKS then
			stack[a] =
				execGetTableSlow(tstate, depth, pc, stack[pdata.argB[pc]], auxVal[pc], ctx.insnCount, 0, math.huge)
		else
			execSetTableSlow(
				tstate,
				depth,
				pc,
				stack[pdata.argB[pc]],
				auxVal[pc],
				stack[a],
				pdata.argC[pc],
				ctx.insnCount,
				0,
				math.huge
			)
		end
		return pc + 2
	elseif op == VOP_CMPPROTO then
		local fn, expectedFunid = stack[a], auxVal[pc]
		local cmeta = if fn ~= nil then closureMeta[fn] else nil
		local fid = if cmeta ~= nil then (cmeta.proto :: any).funid else nil
		if
			cmeta ~= nil
			and (fid == expectedFunid or (fid == nil and cmeta.ctx == ctx and cmeta.proto.id == expectedFunid))
		then
			return pc + 2
		end
		return pdata.argD[pc]
	elseif op == VOP_COVERAGE then
		local covMap, pid = ctx.coverage or {}, meta.proto.id + 1
		local protoCov: { number } = covMap[pid] or {}
		ctx.coverage, covMap[pid] = covMap, protoCov
		local hits = protoCov[pc] or 0
		if hits < 0x7fffff then
			protoCov[pc] = hits + 1
		end
		return pc + 1
	elseif op == VOP_BREAK then
		if ctx.onBreak then
			ctx.onBreak(RuntimeEnv.getLineForPc(meta.proto, pc), RuntimeEnv.buildDebugFrameInfo(meta, depth, pc))
		end
		return pc + 1
	elseif op == VOP_CAPTURE or op == VOP_NOP then
		return pc + 1
	end
	error("unsupported opcode: " .. tostring(op), 0)
end

@native
local function acquireDepthStack(
	tstate: ThreadState,
	depth: number,
	minCap: number,
	clearIfNeeded: boolean
): { [number]: any }
	local st = tstate.fStack[depth]
	if st ~= nil and (tstate.fStackCap[depth] or 0) >= minCap then
		if clearIfNeeded then
			table.clear(st)
		end
		return st
	end
	local cap = if minCap <= 16 then 16 elseif minCap <= 32 then 32 else minCap
	st = table.create(cap)
	tstate.fStack[depth], tstate.fStackCap[depth] = st, cap
	return st
end
@native
local function acquireVarargsBuf(tstate: ThreadState, depth: number, nvarargs: number): { [number]: any }
	local vbuf = tstate.fVarargsBuf[depth]
	if vbuf == nil or (tstate.fVarargsCap[depth] or 0) < nvarargs then
		local cap = math.max(8, nvarargs)
		vbuf = table.create(cap)
		tstate.fVarargsBuf[depth], tstate.fVarargsCap[depth] = vbuf, cap
	end
	return vbuf :: { [number]: any }
end
local function clearDirtyStacks(tstate: ThreadState, fromDepth: number)
	for d = fromDepth, tstate.maxDirtyDepth do
		if tstate.fStack[d] ~= nil then
			table.clear(tstate.fStack[d])
		end
	end
	if tstate.maxDirtyDepth >= fromDepth then
		tstate.maxDirtyDepth = fromDepth - 1
	end
end
@native
local function initFrame(
	tstate: ThreadState,
	meta: ClosureMeta,
	closure: (...any) -> ...any,
	varargs: { [number]: any },
	nvarargs: number,
	numparams: number
): number
	local frameSlots = meta.proto.maxstacksize + nvarargs
	if tstate.activeStackSlots + frameSlots > MAX_ACTIVE_STACK_SLOTS then
		error(if nvarargs > 0 or frameSlots > 255 then "too many results to unpack" else "call stack overflow", 0)
	end
	tstate.activeStackSlots += frameSlots
	local d = tstate.depth + 1
	tstate.depth = d
	if d > tstate.maxDirtyDepth then
		tstate.maxDirtyDepth = d
	end
	if meta.ctx.callLimit ~= nil then
		addActiveCall(meta.ctx, tstate.thread, 1)
	end
	tstate.fIsCFrame[d], tstate.fIsPcall[d], tstate.fCFunc[d], tstate.fCName[d] = false, false, false, false
	tstate.fMeta[d], tstate.fClosure[d], tstate.fStackSlots[d] = meta, closure, frameSlots
	tstate.fVarargs[d], tstate.fNvarargs[d], tstate.fTop[d] = varargs, nvarargs, numparams + 1
	tstate.fOpenUvCount[d], tstate.fHasOpenUv[d], tstate.fPc[d], tstate.fLastLine[d] = 0, false, 1, 0
	return d
end
@native
local function clearFrameVarargs(tstate: ThreadState, d: number)
	local nva = tstate.fNvarargs[d]
	if nva > 0 then
		local va = tstate.fVarargs[d]
		if va == tstate.fVarargsBuf[d] then
			for i = 1, nva do
				va[i] = nil
			end
		end
		tstate.fVarargs[d], tstate.fNvarargs[d] = EMPTY_VARARGS, 0
	end
end
@native
local function releaseTopFrame(tstate: ThreadState, co: thread?)
	local d = tstate.depth
	if tstate.fIsCFrame[d] then
		popCFrame(tstate, d - 1, d)
		return
	end
	local fmeta, slots = tstate.fMeta[d], tstate.fStackSlots[d]
	if
		d <= 1
		or slots > 16
		or (fmeta ~= nil and fmeta.pdata ~= nil and (fmeta.pdata :: PredecodedProto).hasOpenTop)
	then
		table.clear(tstate.fStack[d])
	end
	if fmeta ~= nil and fmeta.ctx.callLimit ~= nil then
		addActiveCall(fmeta.ctx, co or tstate.thread, -1)
	end
	tstate.activeStackSlots -= slots
	tstate.fStackSlots[d], tstate.depth = 0, d - 1
	if d - 1 <= 0 then
		tstate.threadEnv = nil
		clearDirtyStacks(tstate, 1)
	end
	tstate.fMeta[d], tstate.fClosure[d], tstate.fHasOpenUv[d], tstate.fIsCFrame[d], tstate.fIsPcall[d] =
		nil :: any, nil, false, false, false
	if tstate.fNvarargs[d] > 0 then
		clearFrameVarargs(tstate, d)
	end
end

@native
local function pushFrameWithArgs(
	tstate: ThreadState,
	meta: ClosureMeta,
	fn: (...any) -> ...any,
	src: { [number]: any }?,
	argStart: number,
	callArgs: number,
	wrapArgs: boolean
): number
	local ctx, proto, newDepth = meta.ctx, meta.proto, tstate.depth + 1
	local pdata = meta.pdata or getPredecoded(ctx, proto)
	meta.pdata = pdata
	local numparams = proto.numparams
	local nvarargs = if proto.isvararg and callArgs > numparams then callArgs - numparams else 0
	local frameSlots = proto.maxstacksize + nvarargs
	if tstate.activeStackSlots + frameSlots > MAX_ACTIVE_STACK_SLOTS then
		error(if nvarargs > 0 or frameSlots > 255 then "too many results to unpack" else "call stack overflow", 0)
	end
	local calleeStack = acquireDepthStack(tstate, newDepth, proto.maxstacksize, pdata.needsZero)
	local copyParams, wr =
		if callArgs < numparams then callArgs else numparams, if wrapArgs then ctx.resourceLimitWrappers else nil
	for i = 0, copyParams - 1 do
		local v = (src :: { [number]: any })[argStart + i]
		calleeStack[i + 1] = if wrapArgs then wrapVal(ctx, v, wr, true) else v
	end
	for i = copyParams + 1, numparams do
		calleeStack[i] = nil
	end
	local varargs = EMPTY_VARARGS
	if nvarargs > 0 then
		if ctx.maxMemoryBytes ~= nil then
			chargeMemory(ctx, nvarargs * 16)
		end
		varargs = acquireVarargsBuf(tstate, newDepth, nvarargs)
		for i = 0, nvarargs - 1 do
			local v = (src :: { [number]: any })[argStart + numparams + i]
			varargs[i + 1] = if wrapArgs then wrapVal(ctx, v, wr, true) else v
		end
	end
	return initFrame(tstate, meta, fn, varargs, nvarargs, numparams)
end

@native
local function pushCalleeFrame(
	tstate: ThreadState,
	callerDepth: number,
	callerStack: { [number]: any },
	argStart: number,
	callArgs: number,
	fn: (...any) -> ...any,
	meta: ClosureMeta
): number
	local calleeCtx, callerCtx, newDepth = meta.ctx, tstate.fMeta[callerDepth].ctx, tstate.depth + 1
	if calleeCtx.interrupted or calleeCtx.budgetAbortErr ~= nil then
		error(calleeCtx.budgetAbortErr or "execution interrupted", 0)
	elseif callerCtx.interrupted or callerCtx.budgetAbortErr ~= nil then
		error(callerCtx.budgetAbortErr or "execution interrupted", 0)
	elseif
		checkCallLimit(tstate, calleeCtx, newDepth)
		or (calleeCtx ~= callerCtx and checkCallLimit(tstate, callerCtx, newDepth))
	then
		error(
			if callerCtx.callLimit ~= nil or calleeCtx.callLimit ~= nil then "call stack overflow" else "stack overflow",
			0
		)
	end
	if calleeCtx ~= callerCtx and callerCtx.needsHostWrappers and not calleeCtx.needsHostWrappers then
		calleeCtx.needsHostWrappers = true
		markEnvNeedsHostWrappers(calleeCtx.env)
	end
	return pushFrameWithArgs(tstate, meta, fn, callerStack, argStart, callArgs, false)
end

local MM_ARGS: { any } = { nil, nil }
@native
local function tryPushBinaryMm(
	tstate: ThreadState,
	callerDepth: number,
	pc: number,
	a: number,
	mmName: string,
	lhs: any,
	rhs: any
): number
	local mm: any, lt = nil, type(lhs)
	if lt == "table" and type(lockedMetaMap[lhs]) == "table" then
		mm = rawget(lockedMetaMap[lhs], mmName)
	end
	if
		mm == nil
		and (lt == "table" or lt == "number")
		and type(rhs) == "table"
		and type(lockedMetaMap[rhs]) == "table"
	then
		mm = rawget(lockedMetaMap[rhs], mmName)
	end
	local mmMeta = if type(mm) == "function" then closureMeta[mm] else nil
	if mmMeta == nil or (tstate.fMeta[callerDepth].ctx.isGuarded and mmMeta.ctx ~= tstate.fMeta[callerDepth].ctx) then
		return 0
	end
	tstate.fPc[callerDepth], tstate.fRetPc[callerDepth], tstate.fCallA[callerDepth], tstate.fCallNRes[callerDepth] =
		pc, pc + 1, a, 1
	MM_ARGS[1], MM_ARGS[2] = lhs, rhs
	local nd = pushCalleeFrame(tstate, callerDepth, MM_ARGS, 1, 2, mm, mmMeta)
	MM_ARGS[1], MM_ARGS[2] = nil, nil
	return nd
end

@native
local function pushInVmPcallFrame(
	tstate: ThreadState,
	callerDepth: number,
	callerStack: { [number]: any },
	a: number,
	callArgs: number,
	nresults: number,
	returnPc: number,
	argFn: (...any) -> ...any,
	argMeta: ClosureMeta
): number
	local callerCtx = tstate.fMeta[callerDepth].ctx
	if checkCallLimit(tstate, callerCtx, tstate.depth + 1) then
		error(stackOverflowMsg(callerCtx), 0)
	end
	local cDepth = pushCFrame(tstate, hostPcall, "pcall")
	tstate.fIsPcall[cDepth], tstate.fSavedPcallDepth[cDepth], tstate.pcallDepth = true, tstate.pcallDepth, cDepth
	tstate.fCallA[cDepth], tstate.fCallNRes[cDepth], tstate.fRetPc[cDepth] = a, nresults, returnPc
	if tstate.xpcallCaptureDepth > 0 or tstate.xpcallSnapshot ~= nil then
		tstate.fSavedXpcallDepth[cDepth], tstate.fSavedXpcallSnap[cDepth], tstate.fSavedXpcallIns[cDepth] =
			tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth
		tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth = 0, nil, 0
	end
	return pushCalleeFrame(
		tstate,
		callerDepth,
		callerStack,
		a + 2,
		if callArgs > 1 then callArgs - 1 else 0,
		argFn,
		argMeta
	)
end

@native
local function restorePcallXpcallState(tstate: ThreadState, pcallDepth: number)
	if tstate.fSavedXpcallDepth[pcallDepth] ~= nil then
		tstate.xpcallCaptureDepth = tstate.fSavedXpcallDepth[pcallDepth] :: number
		tstate.xpcallSnapshot = tstate.fSavedXpcallSnap[pcallDepth]
		tstate.xpcallSnapshotInsertDepth = tstate.fSavedXpcallIns[pcallDepth] or 0
	end
end
@native
local function deliverPcallError(tstate: ThreadState, pcallDepth: number, formatted: any): number
	local realCallerDepth = pcallDepth - 1
	local realStack, pA, pNRes = tstate.fStack[realCallerDepth], tstate.fCallA[pcallDepth], tstate.fCallNRes[pcallDepth]
	if pNRes ~= 0 then
		realStack[pA] = false
		if pNRes >= 2 or pNRes < 0 then
			realStack[pA + 1] = formatted
			if pNRes < 0 then
				tstate.fTop[realCallerDepth] = pA + 2
			else
				for i = 2, pNRes - 1 do
					realStack[pA + i] = nil
				end
			end
		end
	end
	restorePcallXpcallState(tstate, pcallDepth)
	local retPc = tstate.fRetPc[pcallDepth]
	popCFrame(tstate, realCallerDepth, pcallDepth)
	tstate.fPc[realCallerDepth] = retPc
	return realCallerDepth
end

@native
local function returnFromFrameSlow(
	tstate: ThreadState,
	calleeDepth: number,
	calleeStack: { [number]: any },
	retA: number,
	retB: number,
	isPcall: boolean
): number
	local actualRets = if retB == 0 then (tstate.fTop[calleeDepth] - retA) else (retB - 1)
	if actualRets < 0 then
		actualRets = 0
	end
	local slotDepth = calleeDepth - 1
	local dstDepth = if isPcall then calleeDepth - 2 else slotDepth
	local dstStack, dstA, nRes, off =
		tstate.fStack[dstDepth], tstate.fCallA[slotDepth], tstate.fCallNRes[slotDepth], if isPcall then 1 else 0
	if isPcall and nRes ~= 0 then
		dstStack[dstA] = true
	end
	if nRes < 0 then
		if tstate.activeStackSlots + actualRets + off > MAX_ACTIVE_STACK_SLOTS then
			error("too many results to unpack", 0)
		end
		for i = 0, actualRets - 1 do
			dstStack[dstA + off + i] = calleeStack[retA + i]
		end
		tstate.fTop[dstDepth] = dstA + off + actualRets
	elseif nRes > off then
		local need = nRes - off
		local nCopy = if actualRets < need then actualRets else need
		for i = 0, nCopy - 1 do
			dstStack[dstA + off + i] = calleeStack[retA + i]
		end
		for i = nCopy, need - 1 do
			dstStack[dstA + off + i] = nil
		end
	end
	local retPc = tstate.fRetPc[slotDepth]
	if isPcall then
		restorePcallXpcallState(tstate, slotDepth)
		releaseTopFrame(tstate)
		popCFrame(tstate, dstDepth, slotDepth)
	else
		releaseTopFrame(tstate)
	end
	tstate.fPc[dstDepth] = retPc
	return dstDepth
end

@native
local function unpackAndReleaseEntryFrame(
	tstate: ThreadState,
	depth: number,
	stack: { [number]: any },
	a: number,
	b: number
): ...any
	local nret = if b == 0 then (tstate.fTop[depth] - a) else (b - 1)
	if nret <= 0 then
		tstate.entryRetCount = 0
		releaseTopFrame(tstate)
		return
	elseif nret <= 2 then
		local r1, r2 = stack[a], if nret == 2 then stack[a + 1] else nil
		tstate.entryRetCount = nret
		releaseTopFrame(tstate)
		return r1, r2
	end
	table.move(stack, a, a + nret - 1, 1, tstate.entryRets)
	tstate.entryRetCount = nret
	releaseTopFrame(tstate)
	return
end

@native
local function execFastPcallOp(
	tstate: ThreadState,
	depth: number,
	pc: number,
	a: number,
	isGuarded: boolean,
	ic: number,
	bsp: number,
	thr: number
): (number, number, number, number)
	local meta = tstate.fMeta[depth]
	local ctx, pdata = meta.ctx, meta.pdata :: PredecodedProto
	if a == 0 and bit32.btest(ctx.safeRootsMask, RuntimeEnv.ROOT_BIT_PCALL) then
		local stack = tstate.fStack[depth]
		local ra, callB, callNresults, afterCallPc = pdata.auxVal[pc], pdata.argB[pc], pdata.argC[pc], pdata.argD[pc]
		local callArgs = if callB == 0 then (tstate.fTop[depth] - (ra + 1)) else (callB - 1)
		local rawFn = if callArgs >= 1 then stack[ra + 1] else nil
		local argFn = if ctx.needsHostWrappers and rawFn ~= nil
			then wrapExtractedValue(rawFn, ctx.resourceLimitWrappers)
			else rawFn
		local argMeta = if type(argFn) == "function" then closureMeta[argFn] else nil
		if argMeta ~= nil then
			if isGuarded then
				ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
			else
				tstate.fPc[depth] = pc
			end
			return pushInVmPcallFrame(tstate, depth, stack, ra, callArgs, callNresults, afterCallPc, argFn, argMeta),
				1,
				ic,
				thr
		end
	end
	return depth, pc + 1, ic, thr
end

@native
local function execCallSlow(
	tstate: ThreadState,
	entryDepth: number,
	depth: number,
	pc: number,
	a: number,
	b: number,
	nresults: number,
	afterPc: number,
	fn: any,
	calleeMeta: ClosureMeta?,
	ic: number,
	thr: number
): (number, number, number, number)
	local stack, ctx = tstate.fStack[depth], tstate.fMeta[depth].ctx
	local hasLimits = ctx.hasLimits
	tstate.fPc[depth] = pc
	if hasLimits then
		ctx.insnCount = ic
	end
	if calleeMeta ~= nil then
		tstate.fRetPc[depth], tstate.fCallA[depth], tstate.fCallNRes[depth] = afterPc, a, nresults
		local callArgs = if b == 0 then (tstate.fTop[depth] - (a + 1)) else (b - 1)
		return pushCalleeFrame(tstate, depth, stack, a + 1, callArgs, fn, calleeMeta), 1, ic, thr
	elseif fn == hostPcall then
		local callArgs = if b == 0 then (tstate.fTop[depth] - (a + 1)) else (b - 1)
		local rawFn = if callArgs >= 1 then stack[a + 1] else nil
		local argFn = if ctx.needsHostWrappers and rawFn ~= nil
			then wrapExtractedValue(rawFn, ctx.resourceLimitWrappers)
			else rawFn
		local argMeta = if type(argFn) == "function" then closureMeta[argFn] else nil
		if argMeta ~= nil then
			return pushInVmPcallFrame(tstate, depth, stack, a, callArgs, nresults, afterPc, argFn, argMeta), 1, ic, thr
		end
	elseif fn == RuntimeEnv.vmError or fn == hostError then
		local recDepth = tryInVmPcallError(tstate, entryDepth, depth, pc, a, b, ic)
		if recDepth > 0 then
			return recDepth, tstate.fPc[recDepth], ic, thr
		end
	end
	execCall(tstate, depth, a, b, nresults)
	if hasLimits then
		ic, thr = ctx.insnCount, computeCheckThreshold(ctx)
	end
	if ctx.isGuarded then
		local abortErr = getBudgetAbortErr(ctx)
		if abortErr ~= nil then
			error(abortErr, 0)
		end
	end
	return depth, afterPc, ic, thr
end

@native
local function switchCtx(
	oldCtx: ModuleContext,
	newCtx: ModuleContext,
	saveOld: boolean,
	ic: number
): (boolean, boolean, boolean, number, number)
	if saveOld and oldCtx.hasLimits then
		oldCtx.insnCount = ic
	end
	local hl = newCtx.hasLimits
	return newCtx.isGuarded,
		hl,
		newCtx.hasLineHook,
		newCtx.insnCount,
		if hl then computeCheckThreshold(newCtx) else math.huge
end

@native
local function runLoop(tstate: ThreadState, entryDepth: number, resumed: boolean?): ...any
	local fStack, fMeta, fPc = tstate.fStack, tstate.fMeta, tstate.fPc
	local fRetPc, fCallA, fCallNRes = tstate.fRetPc, tstate.fCallA, tstate.fCallNRes
	local fClosure, fHasOpenUv, fIsPcall, fStackSlots =
		tstate.fClosure, tstate.fHasOpenUv, tstate.fIsPcall, tstate.fStackSlots
	local depth = tstate.depth
	local meta = fMeta[depth]
	local ctx, stack, upvals, pdata = meta.ctx, fStack[depth], meta.upvals, meta.pdata :: PredecodedProto
	local ops, argA, argB, argC, argD, auxVal = pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
	local pc, curClosure = fPc[depth], fClosure[depth]
	local isGuarded, hasLimits, hasLineHook = ctx.isGuarded, ctx.hasLimits, ctx.hasLineHook
	local ic, thr, bsp = ctx.insnCount, if hasLimits then computeCheckThreshold(ctx) else math.huge, pc
	if isGuarded and ctx.hasDebugHooks and not resumed then
		ic, thr = fireOnCallHook(ctx, meta, depth, pc, ic, thr)
	end

	while true do
		if hasLineHook then
			ic, thr = fireOnLineHook(ctx, tstate, meta, depth, pc, ic, thr)
		end
		local op, a = ops[pc], argA[pc]

		if op <= 15 then
			if op <= 7 then
				if op <= 3 then
					if op == VOP_MOVE then
						stack[a] = stack[argB[pc]]
					elseif op == VOP_LOADN then
						stack[a] = argD[pc]
					elseif op == VOP_LOADK then
						stack[a] = auxVal[pc]
					else -- VOP_ADDK
						local lhs, rhs = stack[argB[pc]], auxVal[pc]
						if type(lhs) == "number" then
							stack[a] = lhs + rhs
						else
							stack[a], ic, thr = execArithSlow(tstate, depth, pc, op, lhs, rhs, ic, bsp, thr)
							bsp = pc + 1
						end
					end
					pc += 1
				elseif op <= 6 then
					local lhs, rhs = stack[argB[pc]], auxVal[pc]
					if type(lhs) == "number" then
						stack[a] = if op == VOP_SUBK then lhs - rhs elseif op == VOP_MULK then lhs * rhs else lhs % rhs
					else
						stack[a], ic, thr = execArithSlow(tstate, depth, pc, op, lhs, rhs, ic, bsp, thr)
						bsp = pc + 1
					end
					pc += 1
				else -- VOP_FORNLOOP
					local step = stack[a + 1]
					local idx = stack[a + 2] + step
					stack[a + 2] = idx
					if if step > 0 then idx <= stack[a] else stack[a] <= idx then
						local target = argD[pc]
						if hasLimits then
							ic += if pc >= bsp then (pc - bsp + 1) else 1
							if ic >= thr then
								ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, true)
							end
							bsp = target
						end
						pc = target
					else
						pc += 1
					end
				end
			elseif op <= 9 then
				if op == VOP_GETTABLEKS then
					local tbl, k = stack[argB[pc]], auxVal[pc]
					if type(tbl) == "table" and tbl ~= meta.env then
						local val = rawget(tbl, k)
						if val == nil then
							local mt = lockedMetaMap[tbl]
							if mt ~= nil then
								local idx = rawget(mt, "__index")
								val = if type(idx) == "table" then rawget(idx :: { [any]: unknown }, k) else nil
							elseif getmetatable(tbl :: any) == nil then
								stack[a], pc = nil, pc + 2
								continue
							end
							if val == nil and not isGuarded then
								fPc[depth] = pc
								val = tbl[k]
							end
						end
						if val ~= nil or not isGuarded then
							if
								val ~= nil
								and ctx.needsHostWrappers
								and (type(val) == "function" or type(val) == "table")
							then
								val = wrapExtractedValue(val, ctx.resourceLimitWrappers)
							end
							stack[a], pc = val, pc + 2
							continue
						end
					end
					stack[a], ic, thr = execGetTableSlow(tstate, depth, pc, tbl, k, ic, bsp, thr)
					bsp = pc + 2
				else -- VOP_SETTABLEKS
					local tbl, k, val = stack[argB[pc]], auxVal[pc], stack[a]
					if
						type(tbl) == "table"
						and tbl ~= meta.env
						and argC[pc] == 0
						and ((type(val) ~= "table" and type(val) ~= "function" and type(val) ~= "userdata") or (envContexts[tbl] == nil and cleanVmEnvs[tbl] == nil))
						and (
							not isGuarded
							or (
								not ctx.hasWriteLimits
								and not table.isfrozen(tbl)
								and (rawget(tbl, k) ~= nil or getmetatable(tbl :: any) == nil)
							)
						)
					then
						if not isGuarded then
							fPc[depth] = pc
						end
						tbl[k] = val
					else
						ic, thr = execSetTableSlow(tstate, depth, pc, tbl, k, val, argC[pc], ic, bsp, thr)
						bsp = pc + 2
					end
				end
				pc += 2
			elseif op <= 13 then
				if op ~= VOP_CALL then
					if op == VOP_NAMECALL_CALL then
						local obj, methodName = stack[argB[pc]], auxVal[pc]
						stack[a + 1] = obj
						local resolved: any = nil
						if type(obj) == "table" and obj ~= meta.env then
							resolved = rawget(obj, methodName)
							if resolved == nil then
								local mt = lockedMetaMap[obj]
								local idx = if type(mt) == "table" then rawget(mt, "__index") else nil
								resolved = if type(idx) == "table"
									then rawget(idx :: { [any]: unknown }, methodName)
									else nil
								if resolved == nil and not isGuarded then
									fPc[depth] = pc
									resolved = obj[methodName]
									if resolved == nil then
										throwMissingMethod(obj, methodName)
									end
								end
							end
						elseif type(obj) == "string" and not ctx.blockStringMethods then
							resolved = (string :: any)[methodName]
						end
						if resolved ~= nil then
							if
								(ctx.needsHostWrappers or HOST_WRAPPERS[resolved] ~= nil)
								and (type(resolved) == "function" or type(resolved) == "table")
							then
								resolved = wrapExtractedValue(resolved, ctx.resourceLimitWrappers)
							elseif type(resolved) == "userdata" and typeofFn(resolved) == "Instance" then
								resolved = resolveShadowedInstanceMethod(obj, methodName, resolved)
							end
							stack[a] = resolved
						else
							stack[a], ic, thr =
								execGuardedLookup(tstate, depth, pc, true, obj, methodName, ic, bsp, thr)
							bsp = pc + 2
						end
					elseif op == VOP_GETTABLEKS_CALL then
						local tbl, k = stack[argB[pc]], auxVal[pc]
						local val = if type(tbl) == "table" and tbl ~= meta.env then rawget(tbl, k) else nil
						if val ~= nil then
							if ctx.needsHostWrappers and (type(val) == "function" or type(val) == "table") then
								val = wrapExtractedValue(val, ctx.resourceLimitWrappers)
							end
							stack[a] = val
						elseif type(tbl) == "table" and tbl ~= meta.env and getmetatable(tbl :: any) == nil then
							stack[a] = nil
						else
							stack[a], ic, thr = execGetTableSlow(tstate, depth, pc, tbl, k, ic, bsp, thr)
							bsp = pc + 2
						end
					else -- VOP_GETIMPORT_CALL
						local v = if ctx.safeenv then pdata.kVals[argD[pc]] else nil
						if v ~= nil then
							stack[a] = v
						else
							stack[a], ic, thr = execGuardedLookup(tstate, depth, pc, false, nil, nil, ic, bsp, thr)
							bsp = pc + 2
						end
					end
					pc += 2
					if hasLineHook then
						continue
					end
				end
				if hasLimits then
					ic += if pc >= bsp then (pc - bsp + 1) else 1
					if ic >= thr then
						ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, true)
					end
				end
				local fn, b, nresults = stack[a], argB[pc], argC[pc]
				local calleeMeta = if fn == curClosure then meta elseif fn ~= nil then closureMeta[fn] else nil
				if calleeMeta ~= nil and not calleeMeta.proto.isvararg and b > 0 and calleeMeta.ctx == ctx then
					local calleeProto, nd = calleeMeta.proto, depth + 1
					local maxstack = calleeProto.maxstacksize
					if
						(if isGuarded then checkCallLimit(tstate, ctx, nd) else nd >= 20000 + tstate.callLimitHeadroom)
						or tstate.activeStackSlots + maxstack > MAX_ACTIVE_STACK_SLOTS
					then
						fPc[depth] = pc
						if hasLimits then
							ctx.insnCount = ic
						end
						error(
							if tstate.activeStackSlots + maxstack > MAX_ACTIVE_STACK_SLOTS
								then "call stack overflow"
								else stackOverflowMsg(ctx),
							0
						)
					end
					tstate.activeStackSlots += maxstack
					local calleePdata = calleeMeta.pdata :: PredecodedProto
					fPc[depth], fRetPc[depth], fCallA[depth], fCallNRes[depth] = pc, argD[pc], a, nresults
					depth, tstate.depth = nd, nd
					if nd > tstate.maxDirtyDepth then
						tstate.maxDirtyDepth = nd
					end
					local calleeStack = fStack[nd]
					if calleeStack == nil or (tstate.fStackCap[nd] or 0) < maxstack then
						local cap = if maxstack <= 16 then 16 elseif maxstack <= 32 then 32 else maxstack
						calleeStack = table.create(cap)
						fStack[nd], tstate.fStackCap[nd] = calleeStack, cap
						tstate.fIsCFrame[nd], fIsPcall[nd], fHasOpenUv[nd], tstate.fNvarargs[nd], tstate.fOpenUvCount[nd] =
							false, false, false, 0, 0
					elseif calleePdata.needsZero then
						table.clear(calleeStack)
					end
					local numparams = calleeProto.numparams
					fMeta[nd], fClosure[nd], fStackSlots[nd], tstate.fTop[nd], tstate.fLastLine[nd] =
						calleeMeta, fn, maxstack, numparams + 1, 0
					local copyParams = if b - 1 < numparams then b - 1 else numparams
					if copyParams == 1 then
						calleeStack[1] = stack[a + 1]
					elseif copyParams == 2 then
						calleeStack[1], calleeStack[2] = stack[a + 1], stack[a + 2]
					elseif copyParams > 2 then
						for i = 1, copyParams do
							calleeStack[i] = stack[a + i]
						end
					end
					for i = copyParams + 1, numparams do
						calleeStack[i] = nil
					end
					if isGuarded and ctx.callLimit ~= nil then
						addActiveCall(ctx, tstate.thread, 1)
					end
					stack, curClosure = calleeStack, fn
					if calleeMeta ~= meta then
						meta, upvals, pdata = calleeMeta, calleeMeta.upvals, calleePdata
						ops, argA, argB, argC, argD, auxVal =
							pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
					end
					pc, bsp = 1, 1
					if isGuarded and ctx.hasDebugHooks then
						ic, thr = fireOnCallHook(ctx, meta, nd, 1, ic, thr)
					end
					continue
				end
				local nextDepth, nextPc, nic, nthr =
					execCallSlow(tstate, entryDepth, depth, pc, a, b, nresults, argD[pc], fn, calleeMeta, ic, thr)
				ic, thr = nic, nthr
				if nextDepth ~= depth then
					local isPushed = nextDepth > depth
					depth, stack, curClosure = nextDepth, fStack[nextDepth], fClosure[nextDepth]
					local nm = fMeta[depth]
					if nm ~= meta then
						meta, upvals, pdata = nm, nm.upvals, nm.pdata :: PredecodedProto
						if nm.ctx ~= ctx then
							isGuarded, hasLimits, hasLineHook, ic, thr = switchCtx(ctx, nm.ctx, not isPushed, ic)
							ctx = nm.ctx
						end
						ops, argA, argB, argC, argD, auxVal =
							pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
					end
					if isPushed and isGuarded and ctx.hasDebugHooks then
						ic, thr = fireOnCallHook(ctx, meta, depth, 1, ic, thr)
					end
				end
				pc, bsp = nextPc, nextPc
			elseif op == VOP_RETURN then
				if hasLimits then
					ic += if pc >= bsp then (pc - bsp + 1) else 1
					if ic >= thr then
						ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, false)
					end
				end
				if isGuarded and ctx.hasDebugHooks and ctx.onReturn then
					fPc[depth] = pc
					if hasLimits then
						ctx.insnCount = ic
					end
					ctx.onReturn(RuntimeEnv.buildDebugFrameInfo(meta, depth, pc))
					if hasLimits then
						ic, thr = ctx.insnCount, computeCheckThreshold(ctx)
					end
				end
				if fHasOpenUv[depth] then
					closeUpvals(tstate, depth, 1)
				end
				local retB = argB[pc]
				if depth > entryDepth + 1 then
					local callerDepth, dstD = depth - 1, 0
					if fIsPcall[callerDepth] then
						if
							fCallNRes[callerDepth] == 2
							and retB == 2
							and tstate.fSavedXpcallDepth[callerDepth] == nil
						then
							dstD = depth - 2
							local dstStack, dstA = fStack[dstD], fCallA[callerDepth]
							dstStack[dstA], dstStack[dstA + 1] = true, stack[a]
							tstate.pcallDepth, tstate.fSavedPcallDepth[callerDepth] =
								tstate.fSavedPcallDepth[callerDepth] or 0, nil
							tstate.fIsCFrame[callerDepth], fIsPcall[callerDepth], tstate.fCFunc[callerDepth], tstate.fCName[callerDepth] =
								false, false, false, false
						else
							depth = returnFromFrameSlow(tstate, depth, stack, a, retB, true)
						end
					else
						local callNRes = fCallNRes[callerDepth]
						if callNRes == 1 then
							fStack[callerDepth][fCallA[callerDepth]] = if retB == 1
								then nil
								elseif retB == 0 then (if tstate.fTop[depth] - a >= 1 then stack[a] else nil)
								else stack[a]
							dstD = callerDepth
						elseif callNRes == 0 then
							dstD = callerDepth
						else
							depth = returnFromFrameSlow(tstate, depth, stack, a, retB, false)
						end
					end
					if dstD > 0 then
						local slots = fStackSlots[depth]
						if slots > 16 or pdata.hasOpenTop then
							table.clear(stack)
						end
						if isGuarded and ctx.callLimit ~= nil then
							addActiveCall(ctx, tstate.thread, -1)
						end
						tstate.activeStackSlots -= slots
						fStackSlots[depth], fMeta[depth], fClosure[depth] = 0, nil :: any, nil
						if tstate.fNvarargs[depth] > 0 then
							clearFrameVarargs(tstate, depth)
						end
						depth, tstate.depth, fPc[dstD] = dstD, dstD, fRetPc[callerDepth]
					end
					stack, curClosure = fStack[depth], fClosure[depth]
					local cm = fMeta[depth]
					if cm ~= meta then
						meta, upvals, pdata = cm, cm.upvals, cm.pdata :: PredecodedProto
						if cm.ctx ~= ctx then
							if ctx.needsHostWrappers and not cm.ctx.needsHostWrappers then
								cm.ctx.needsHostWrappers = true
								markEnvNeedsHostWrappers(cm.ctx.env)
							end
							isGuarded, hasLimits, hasLineHook, ic, thr = switchCtx(ctx, cm.ctx, true, ic)
							ctx = cm.ctx
						end
						ops, argA, argB, argC, argD, auxVal =
							pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
					end
					pc = fPc[depth]
					bsp = pc
					continue
				end
				if hasLimits then
					ctx.insnCount = ic
				end
				return unpackAndReleaseEntryFrame(tstate, depth, stack, a, retB)
			else -- VOP_ADD
				local lhs, rhs = stack[argB[pc]], stack[argC[pc]]
				if type(lhs) == "number" and type(rhs) == "number" then
					stack[a] = lhs + rhs
					pc += 1
				else
					if isGuarded then
						ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
					else
						fPc[depth] = pc
					end
					local mmDepth = tryPushBinaryMm(tstate, depth, pc, a, "__add", lhs, rhs)
					if mmDepth > 0 then
						depth, stack, curClosure = mmDepth, fStack[mmDepth], fClosure[mmDepth]
						local nm = fMeta[depth]
						if nm ~= meta then
							meta, upvals, pdata = nm, nm.upvals, nm.pdata :: PredecodedProto
							if nm.ctx ~= ctx then
								isGuarded, hasLimits, hasLineHook, ic, thr = switchCtx(ctx, nm.ctx, false, ic)
								ctx = nm.ctx
							end
							ops, argA, argB, argC, argD, auxVal =
								pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
						end
						pc, bsp = 1, 1
						if isGuarded and ctx.hasDebugHooks then
							ic, thr = fireOnCallHook(ctx, meta, depth, 1, ic, thr)
						end
						continue
					end
					bsp = pc + 1
					stack[a], ic, thr = execArithSlow(tstate, depth, pc, op, lhs, rhs, ic, 0, thr)
					pc += 1
				end
			end
		elseif op <= 31 then
			if op <= 21 then
				if op == VOP_LOADN_JUMPIFCMP then
					local imm = auxVal[pc]
					stack[argB[pc]] = imm
					local lhs = stack[a]
					if hasLineHook or type(lhs) ~= "number" then
						pc += 1
					else
						local sub = argC[pc]
						local taken = if sub <= 2
							then (if sub == 0 then lhs < imm elseif sub == 1 then lhs <= imm else lhs == imm)
							elseif sub == 3 then lhs ~= imm
							elseif sub == 4 then not (lhs <= imm)
							else not (lhs < imm)
						if taken then
							local target = argD[pc]
							if hasLimits then
								ic += if pc + 1 >= bsp then (pc + 2 - bsp) else 1
								if ic >= thr then
									ic, thr = reloadBudget(ctx, tstate, depth, pc + 1, ic, target <= pc + 1)
								end
								bsp = target
							end
							pc = target
						else
							pc += 3
						end
					end
				elseif op == VOP_ADDK_FORNLOOP or op == VOP_ADD_FORNLOOP then
					local isK = op == VOP_ADDK_FORNLOOP
					local lhs, rhs = stack[argB[pc]], if isK then auxVal[pc] else stack[argC[pc]]
					if type(lhs) == "number" and (isK or type(rhs) == "number") then
						stack[a] = lhs + rhs
					else
						stack[a], ic, thr = execArithSlow(tstate, depth, pc, op, lhs, rhs, ic, bsp, thr)
						bsp, pc = pc + 1, pc + 1
						continue
					end
					if hasLineHook then
						pc += 1
					else
						local fa = if isK then argC[pc] else auxVal[pc]
						local step = stack[fa + 1]
						local idx = stack[fa + 2] + step
						stack[fa + 2] = idx
						if if step > 0 then idx <= stack[fa] else stack[fa] <= idx then
							local target = argD[pc]
							if hasLimits then
								ic += if pc + 1 >= bsp then (pc + 2 - bsp) else 1
								if ic >= thr then
									ic, thr = reloadBudget(ctx, tstate, depth, pc + 1, ic, true)
								end
								bsp = target
							end
							pc = target
						else
							pc += 2
						end
					end
				elseif op == VOP_AFFINE_K then
					local lhs, c = stack[argB[pc]], argC[pc]
					local tmp = bit32.rshift(c, 1)
					if not hasLineHook and type(lhs) == "number" then
						local prod = lhs * auxVal[pc]
						stack[tmp], stack[a] =
							prod, if bit32.band(c, 1) == 0 then (prod + argD[pc]) else (prod - argD[pc])
						pc += 2
					else
						if type(lhs) == "number" then
							stack[tmp] = lhs * auxVal[pc]
						else
							stack[tmp], ic, thr = execArithSlow(tstate, depth, pc, op, lhs, auxVal[pc], ic, bsp, thr)
							bsp = pc + 1
						end
						pc += 1
					end
				elseif op == VOP_ADDK_JUMPBACK then
					local lhs = stack[argB[pc]]
					if type(lhs) == "number" then
						stack[a] = lhs + auxVal[pc]
					else
						stack[a], ic, thr = execArithSlow(tstate, depth, pc, op, lhs, auxVal[pc], ic, bsp, thr)
						bsp, pc = pc + 1, pc + 1
						continue
					end
					if hasLineHook then
						pc += 1
					else
						local target = argD[pc]
						if hasLimits then
							ic += if pc + 1 >= bsp then (pc + 2 - bsp) else 1
							if ic >= thr then
								ic, thr = reloadBudget(ctx, tstate, depth, pc + 1, ic, true)
							end
							bsp = target
						end
						pc = target
					end
				else -- VOP_GETTABLE_JUMPIFCMP
					local tbl, k = stack[argB[pc]], stack[argC[pc]]
					if not hasLineHook and type(tbl) == "table" and tbl ~= meta.env then
						local val = rawget(tbl, k)
						if type(val) == "number" then
							stack[a] = val
							local packed = auxVal[pc]
							local rhs = stack[bit32.band(packed, 511)]
							if type(rhs) == "number" then
								local sub = bit32.rshift(packed, 9)
								local taken = if sub == 0
									then val < rhs
									elseif sub == 1 then val <= rhs
									elseif sub == 2 then not (val <= rhs)
									else not (val < rhs)
								if taken then
									local target = argD[pc]
									if hasLimits then
										ic += if pc + 1 >= bsp then (pc + 2 - bsp) else 1
										if ic >= thr then
											ic, thr = reloadBudget(ctx, tstate, depth, pc + 1, ic, target <= pc + 1)
										end
										bsp = target
									end
									pc = target
								else
									pc += 3
								end
								continue
							end
							pc += 1
							continue
						end
					end
					stack[a], ic, thr = execGetTableSlow(tstate, depth, pc, tbl, k, ic, bsp, thr)
					bsp, pc = pc + 1, pc + 1
				end
			elseif op <= 25 then
				if if op == VOP_JUMPIFNOT then not stack[a] elseif op == VOP_JUMPIF then not not stack[a] else true then
					local target = argD[pc]
					if hasLimits then
						ic += if pc >= bsp then (pc - bsp + 1) else 1
						if ic >= thr then
							ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, op == VOP_JUMPBACK or target <= pc)
						end
						bsp = target
					end
					pc = target
				else
					pc += 1
				end
			elseif op <= 28 then
				if op == VOP_GETIMPORT then
					local v = if ctx.safeenv then pdata.kVals[argD[pc]] else nil
					if v ~= nil then
						stack[a] = v
					else
						stack[a], ic, thr = execGuardedLookup(tstate, depth, pc, false, nil, nil, ic, bsp, thr)
						bsp = pc + 2
					end
					pc += 2
				else -- VOP_GETTABLE (27), VOP_GETTABLEN (28)
					local tbl, k = stack[argB[pc]], if op == VOP_GETTABLE then stack[argC[pc]] else argC[pc]
					local val = if type(tbl) == "table" and tbl ~= meta.env then rawget(tbl, k) else nil
					if val ~= nil then
						if ctx.needsHostWrappers and (type(val) == "function" or type(val) == "table") then
							val = wrapExtractedValue(val, ctx.resourceLimitWrappers)
						end
						stack[a] = val
					elseif type(tbl) == "table" and tbl ~= meta.env and getmetatable(tbl :: any) == nil then
						stack[a] = nil
					else
						stack[a], ic, thr = execGetTableSlow(tstate, depth, pc, tbl, k, ic, bsp, thr)
						bsp = pc + 1
					end
					pc += 1
				end
			else -- VOP_SUB, VOP_MUL, VOP_MOD
				local lhs, rhs = stack[argB[pc]], stack[argC[pc]]
				if type(lhs) == "number" and type(rhs) == "number" then
					stack[a] = if op == VOP_SUB then lhs - rhs elseif op == VOP_MUL then lhs * rhs else lhs % rhs
				else
					stack[a], ic, thr = execArithSlow(tstate, depth, pc, op, lhs, rhs, ic, bsp, thr)
					bsp = pc + 1
				end
				pc += 1
			end
		elseif op <= 53 then
			if op <= 41 then
				if op <= 37 then
					local lhs, rhs = stack[a], stack[argC[pc]]
					local taken: boolean
					if type(lhs) == "number" and type(rhs) == "number" then
						taken = if op <= 34
							then (if op == VOP_JUMPIFLT
								then lhs < rhs
								elseif op == VOP_JUMPIFLE then lhs <= rhs
								else lhs == rhs)
							elseif op == VOP_JUMPIFNOTEQ then lhs ~= rhs
							elseif op == VOP_JUMPIFNOTLE then not (lhs <= rhs)
							else not (lhs < rhs)
					else
						taken, ic, thr = execCompareSlow(tstate, depth, pc, op, lhs, rhs, ic, bsp, thr)
						bsp = pc + 2
					end
					if taken then
						local target = argD[pc]
						if hasLimits then
							ic += if pc >= bsp then (pc - bsp + 1) else 1
							if ic >= thr then
								ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, target <= pc)
							end
							bsp = target
						end
						pc = target
					else
						pc += 2
					end
				elseif op <= 39 then -- VOP_SETTABLE (38), VOP_SETTABLEN (39)
					local isDyn = op == VOP_SETTABLE
					local tbl, k, val = stack[argB[pc]], if isDyn then stack[argC[pc]] else argC[pc], stack[a]
					if
						type(tbl) == "table"
						and (not isDyn or (type(k) == "number" and k == k and tbl ~= meta.env))
						and ((type(val) ~= "table" and type(val) ~= "function" and type(val) ~= "userdata") or (tbl ~= meta.env and envContexts[tbl] == nil and cleanVmEnvs[tbl] == nil))
						and not ctx.hasWriteLimits
						and not table.isfrozen(tbl)
						and (rawget(tbl, k) ~= nil or getmetatable(tbl :: any) == nil)
					then
						tbl[k] = val
					else
						ic, thr =
							execSetTableSlow(tstate, depth, pc, tbl, k, val, if isDyn then -1 else 0, ic, bsp, thr)
						bsp = pc + 1
					end
					pc += 1
				elseif op == VOP_GETUPVAL then
					local uv = upvals[argB[pc]]
					stack[a] = uv[1][uv[2]]
					pc += 1
				else -- VOP_SETUPVAL
					local uv = upvals[argB[pc]]
					uv[1][uv[2]] = stack[a]
					pc += 1
				end
			elseif op <= 44 then
				if op == VOP_GETGLOBAL then
					local key, curEnv = auxVal[pc], meta.env
					if argC[pc] == 0 and ctx.getGlobal == nil then
						local v = rawget(curEnv, key)
						if v ~= nil then
							if ctx.needsHostWrappers and (type(v) == "function" or type(v) == "table") then
								v = wrapExtractedValue(v, ctx.resourceLimitWrappers)
							end
							stack[a], pc = v, pc + 2
							continue
						elseif getmetatable(curEnv :: any) == nil then
							stack[a], pc = nil, pc + 2
							continue
						end
					end
					ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
					bsp = pc + 2
					if argC[pc] ~= 0 then
						invalidateEnvAll(ctx, curEnv)
					end
					local v = if ctx.getGlobal ~= nil then ctx.getGlobal(key, curEnv) else curEnv[key]
					if hasLimits and (ctx.insnCount ~= ic or ctx.interrupted) then
						ic, thr = syncAfterExternal(ctx, tstate, depth, pc, thr)
					end
					stack[a] = wrapExtractedValue(v, ctx.resourceLimitWrappers)
				elseif op == VOP_SETGLOBAL then
					local key, val, curEnv = auxVal[pc], stack[a], meta.env
					if
						argC[pc] == 0
						and ctx.setGlobal == nil
						and (type(val) == "number" or (type(val) ~= "function" and type(val) ~= "table" and type(val) ~= "userdata"))
						and (
							not isGuarded
							or (
								not ctx.hasWriteLimits
								and not table.isfrozen(curEnv)
								and (rawget(curEnv, key) ~= nil or getmetatable(curEnv :: any) == nil)
							)
						)
					then
						if not isGuarded then
							fPc[depth] = pc
						end
						curEnv[key] = val
					else
						ic, thr = execSetTableSlow(tstate, depth, pc, curEnv, key, val, argC[pc], ic, bsp, thr)
						bsp = pc + 2
					end
				else -- VOP_NAMECALL
					local obj = stack[argB[pc]]
					stack[a + 1] = obj
					stack[a], ic, thr = execGuardedLookup(tstate, depth, pc, true, obj, auxVal[pc], ic, bsp, thr)
					bsp = pc + 2
				end
				pc += 2
			elseif op <= 49 then
				local fcRa = pdata.fcRa
				if ctx.safeenv and fcRa ~= nil and op <= VOP_FASTCALL3 then
					local ra = fcRa[pc]
					if ra ~= nil then
						local res: any = nil
						if op == VOP_FASTCALL1 then
							local v1 = stack[argB[pc]]
							if a <= 25 and type(v1) == "number" then
								res = if a == LBF_MATH_ABS
									then math.abs(v1)
									elseif a == LBF_MATH_FLOOR then math.floor(v1)
									elseif a == LBF_MATH_CEIL then math.ceil(v1)
									elseif a == LBF_MATH_SIN then math.sin(v1)
									elseif a == LBF_MATH_COS then math.cos(v1)
									elseif a == LBF_MATH_SQRT then math.sqrt(v1)
									else nil
							elseif a == LBF_TYPE then
								res = type(v1)
							elseif a == LBF_STRING_LEN and type(v1) == "string" then
								res = #v1
							elseif a == LBF_STRING_BYTE and type(v1) == "string" then
								res = string.byte(v1)
							elseif
								a == LBF_TOSTRING
								and ctx.maxStringLength == nil
								and ctx.maxMemoryBytes == nil
								and (type(v1) == "number" or type(v1) == "string" or type(v1) == "boolean")
							then
								res = tostring(v1)
							elseif a == LBF_SELECT_VARARG then
								local nva = tstate.fNvarargs[depth]
								if v1 == "#" then
									res = nva
								elseif type(v1) == "number" and v1 >= 1 and v1 <= nva and math.floor(v1) == v1 then
									res = tstate.fVarargs[depth][v1]
								end
							end
						elseif op <= VOP_FASTCALL2K then
							local v1, v2 = stack[argB[pc]], if op == VOP_FASTCALL2 then stack[argC[pc]] else auxVal[pc]
							if a == LBF_STRING_BYTE and type(v1) == "string" and type(v2) == "number" then
								res = string.byte(v1, v2)
							elseif
								a == LBF_STRING_SUB
								and type(v1) == "string"
								and type(v2) == "number"
								and ctx.maxMemoryBytes == nil
							then
								res = string.sub(v1, v2)
							elseif
								a == LBF_SETMETATABLE
								and type(v1) == "table"
								and (v2 == nil or type(v2) == "table")
								and v1 ~= meta.env
								and v1 ~= ctx.env
								and envContexts[v1] == nil
								and not table.isfrozen(v1)
								and getmetatable(v1 :: any) == nil
							then
								res = setmetatable(v1 :: any, v2 :: any)
								if v2 ~= nil then
									lockedMetaMap[v1] = v2 :: any
								end
							elseif type(v1) == "number" and type(v2) == "number" then
								res = if a == LBF_MATH_MAX
									then math.max(v1, v2)
									elseif a == LBF_MATH_MIN then math.min(v1, v2)
									elseif a == LBF_BIT32_BXOR then bit32.bxor(v1, v2)
									elseif a == LBF_BIT32_BAND then bit32.band(v1, v2)
									elseif a == LBF_BIT32_BOR then bit32.bor(v1, v2)
									elseif a == LBF_BIT32_LSHIFT then bit32.lshift(v1, v2)
									elseif a == LBF_BIT32_RSHIFT then bit32.rshift(v1, v2)
									else nil
							end
						elseif a == LBF_STRING_SUB and ctx.maxMemoryBytes == nil then
							local v1, v2, v3 = stack[argB[pc]], stack[argC[pc]], stack[argB[pc + 1]]
							if type(v1) == "string" and type(v2) == "number" and type(v3) == "number" then
								res = string.sub(v1, v2, v3)
							end
						end
						if res ~= nil then
							stack[ra], pc = res, argD[pc]
							continue
						end
					end
				end
				if isGuarded then
					ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
				else
					fPc[depth] = pc
				end
				pc = execFastcallOp(tstate, pc, op)
				if hasLimits then
					if ctx.insnCount ~= ic or ctx.interrupted or ctx.budgetAbortErr ~= nil then
						ic, thr = syncAfterExternal(ctx, tstate, depth, pc, thr)
					end
					bsp = pc
				end
			elseif op == VOP_NEWCLOSURE or op == VOP_DUPCLOSURE then
				if isGuarded then
					ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
				else
					fPc[depth] = pc
				end
				pc = spawnChildClosure(tstate, depth, pc, a, argD[pc], op == VOP_DUPCLOSURE)
				if hasLimits then
					bsp = pc
				end
			elseif op == VOP_CLOSEUPVALS then
				if fHasOpenUv[depth] then
					closeUpvals(tstate, depth, a)
				end
				pc += 1
			else -- VOP_FORGLOOP
				local gen, nvars, targetPc, tbl, curIdx = stack[a], argC[pc], argD[pc], stack[a + 1], stack[a + 2]
				if
					gen == inext
					and nvars <= 2
					and type(tbl) == "table"
					and (curIdx == nil or type(curIdx) == "number")
				then
					local nextIdx = (curIdx or 0) + 1
					local v2 = rawget(tbl, nextIdx)
					if v2 ~= nil then
						stack[a + 3], stack[a + 2] = nextIdx, nextIdx
						if nvars == 2 then
							if ctx.needsHostWrappers and (type(v2) == "function" or type(v2) == "table") then
								v2 = wrapExtractedValue(v2, ctx.resourceLimitWrappers)
							end
							stack[a + 4] = v2
						end
						if hasLimits then
							ic += if pc >= bsp then (pc - bsp + 1) else 1
							if ic >= thr then
								ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, true)
							end
							bsp = targetPc
						end
						pc = targetPc
					else
						stack[a + 3] = nil
						pc += 2
					end
				else
					ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
					local np = execForGLoopSlow(tstate, depth, pc, a, nvars, targetPc)
					if hasLimits then
						local after = ctx.insnCount
						local metaRan = after ~= ic or ctx.interrupted or ctx.budgetAbortErr ~= nil
						ic = after
						if np ~= pc + 2 then
							if ctx.interrupted or ctx.budgetAbortErr ~= nil or ic >= thr then
								ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, true)
							end
						elseif metaRan then
							ic, thr = syncAfterExternal(ctx, tstate, depth, pc, thr)
						end
						bsp = np
					end
					pc = np
				end
			end
		elseif op == VOP_DUPTABLE and ctx.maxTableSize == nil and ctx.maxMemoryBytes == nil then
			stack[a], pc = table.clone(auxVal[pc]), pc + 1
		elseif op == VOP_NEWTABLE and not isGuarded then
			local alloc, bRaw = argD[pc], argB[pc] - 1
			stack[a], pc =
				if alloc > 0
					then table.create(alloc)
					elseif bRaw > 0 then cloneDuptableSeed(bit32.lshift(1, bRaw - 1))
					else {},
				pc + 2
		elseif op == VOP_LOADNIL then
			stack[a], pc = nil, pc + 1
		elseif op == VOP_LOADB then
			stack[a], pc = argB[pc] ~= 0, argC[pc]
		elseif
			op == VOP_CONCAT
			and argC[pc] <= argB[pc] + 2
			and ctx.maxStringLength == nil
			and ctx.maxMemoryBytes == nil
		then
			local b, c = argB[pc], argC[pc]
			local s1, s2 = stack[b], stack[b + 1]
			if (type(s1) == "string" or type(s1) == "number") and (type(s2) == "string" or type(s2) == "number") then
				if c == b + 1 then
					stack[a], pc = s1 .. s2, pc + 1
					continue
				end
				local s3 = stack[c]
				if type(s3) == "string" or type(s3) == "number" then
					stack[a], pc = s1 .. s2 .. s3, pc + 1
					continue
				end
			end
			if isGuarded then
				ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
			else
				fPc[depth] = pc
			end
			local concatRes = if c == b + 1 then s1 .. s2 else s1 .. s2 .. stack[c]
			if hasLimits and (ctx.insnCount ~= ic or ctx.interrupted or ctx.budgetAbortErr ~= nil) then
				ic, thr = syncAfterExternal(ctx, tstate, depth, pc, thr)
			end
			stack[a], pc, bsp = concatRes, pc + 1, pc + 1
		elseif op == VOP_GETVARARGS then
			local b, nva, va = argB[pc], tstate.fNvarargs[depth], tstate.fVarargs[depth]
			for i = 1, if b == 0 then nva else (b - 1) do
				stack[a + i - 1] = va[i]
			end
			if b == 0 then
				tstate.fTop[depth] = a + nva
			end
			pc += 1
		elseif
			op == VOP_LENGTH
			and (
				type(stack[argB[pc]]) == "string"
				or (type(stack[argB[pc]]) == "table" and getmetatable(stack[argB[pc]] :: any) == nil)
			)
		then
			stack[a], pc = #stack[argB[pc]], pc + 1
		elseif op == 76 then -- VOP_PREPVARARGS
			pc += 1
		elseif op == VOP_FASTPCALL then
			local nd, np, nic, nthr = execFastPcallOp(tstate, depth, pc, a, isGuarded, ic, bsp, thr)
			ic, thr = nic, nthr
			if nd ~= depth then
				depth, stack, curClosure = nd, fStack[nd], fClosure[nd]
				local nm = fMeta[depth]
				if nm ~= meta then
					meta, upvals, pdata = nm, nm.upvals, nm.pdata :: PredecodedProto
					if nm.ctx ~= ctx then
						isGuarded, hasLimits, hasLineHook, ic, thr = switchCtx(ctx, nm.ctx, false, ic)
						ctx = nm.ctx
					end
					ops, argA, argB, argC, argD, auxVal =
						pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
				end
				bsp = np
				if isGuarded and ctx.hasDebugHooks then
					ic, thr = fireOnCallHook(ctx, meta, depth, 1, ic, thr)
				end
			end
			pc = np
		else
			if isGuarded then
				ic, thr = flushBeforeSlow(tstate, depth, pc, ic, bsp, thr)
			else
				fPc[depth] = pc
			end
			local np = stepColdOpcode(tstate, depth, pc, op, a)
			if hasLimits then
				ic, thr = ctx.insnCount, computeCheckThreshold(ctx)
				if ctx.interrupted or ctx.budgetAbortErr ~= nil or ic >= thr then
					ic, thr = reloadBudget(ctx, tstate, depth, pc, ic, np <= pc)
				end
				bsp = np
			end
			pc = np
		end
	end
end

@native
function unwindFrames(tstate: ThreadState, targetDepth: number, co: thread?)
	while tstate.depth > targetDepth do
		local d = tstate.depth
		if not tstate.fIsCFrame[d] and tstate.fHasOpenUv[d] then
			closeUpvals(tstate, d, 1)
		end
		releaseTopFrame(tstate, co)
	end
	if targetDepth <= 0 then
		clearDirtyStacks(tstate, 1)
	end
end

DispatchGuarded.init(resolveNamecall, unwindFrames, deliverPcallError)
local function pushEntryFrame(tstate: ThreadState, meta: ClosureMeta, closure: (...any) -> ...any, ...: any): number
	local nargs = select("#", ...)
	return pushFrameWithArgs(tstate, meta, closure, if nargs > 0 then table.pack(...) else nil, 1, nargs, true)
end
local function captureXpcallSnapshot(tstate: ThreadState, entryDepth: number)
	local existing, prevIns = tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth
	if tstate.depth <= entryDepth or (existing ~= nil and entryDepth >= prevIns) then
		return
	end
	local snap: { SnapshotFrame } = {}
	for i = entryDepth + 1, if existing ~= nil and prevIns < tstate.depth then prevIns else tstate.depth do
		local sf = RuntimeEnv.buildSnapshotFrame(tstate, i)
		if sf ~= nil then
			snap[#snap + 1] = sf :: SnapshotFrame
		end
	end
	if existing ~= nil then
		for _, sf in existing do
			snap[#snap + 1] = sf
		end
	end
	tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth = snap, entryDepth
end
local function tryRecoverInVmPcall(tstate: ThreadState, entryDepth: number, err: unknown): (boolean, unknown)
	local pcallDepth = 0
	for d = tstate.depth, entryDepth + 1, -1 do
		if tstate.fIsPcall[d] then
			pcallDepth = d
			break
		end
	end
	if pcallDepth == 0 then
		return false, nil
	end
	local topIdx, callerDepth = findNearestLuaFrame(tstate), pcallDepth - 1
	local callerCtx = if callerDepth >= 1
			and not tstate.fIsCFrame[callerDepth]
			and tstate.fMeta[callerDepth] ~= nil
		then tstate.fMeta[callerDepth].ctx
		else nil
	local checkCtx = if topIdx >= 1 then tstate.fMeta[topIdx].ctx else callerCtx
	local abortErr = if checkCtx ~= nil then getBudgetAbortErr(checkCtx) else nil
	if
		abortErr ~= nil
		and (topIdx < 1 or callerCtx == nil or callerCtx == checkCtx or getBudgetAbortErr(callerCtx) ~= nil)
	then
		return false, abortErr
	end
	local formatted = if topIdx >= 1 then formatVmError(tstate, topIdx, err, false) else err
	unwindFrames(tstate, pcallDepth)
	deliverPcallError(tstate, pcallDepth, formatted)
	clearErrorState()
	return true, nil
end

local function unpackEntryResults(tstate: ThreadState, r1: any, r2: any): ...any
	local nret = tstate.entryRetCount
	if nret <= 2 then
		if nret == 0 then
			return
		elseif nret == 1 then
			return r1
		end
		return r1, r2
	end
	return table.unpack(tstate.entryRets, 1, nret)
end
local function runLoopRecovering(tstate: ThreadState, entryDepth: number): (boolean, any, any, unknown)
	local resumed = false
	while true do
		local ok, r1, r2 = pcall(runLoop, tstate, entryDepth, resumed)
		if ok then
			return true, r1, r2, nil
		end
		local recovered, overrideErr = tryRecoverInVmPcall(tstate, entryDepth, r1)
		if not recovered then
			return false, r1, nil, overrideErr
		end
		resumed = true
	end
end
local function throwEntryError(
	tstate: ThreadState,
	entryDepth: number,
	ctx: ModuleContext,
	proto: Proto,
	err: unknown
): never
	if entryDepth >= 1 then
		error(formatVmError(tstate, entryDepth, err, false), 0)
	elseif type(err) == "string" or type(err) == "number" then
		error(string.format("%s:%d: %s", ctx.shortSrc, proto.linedefined or 0, tostring(err)), 0)
	end
	error(err, 0)
end

invokeClosure = function(meta: ClosureMeta, ...: any): ...any
	local tstate = RuntimeEnv.getThreadState()
	local entryDepth, ctx = tstate.depth, meta.ctx
	local abortErr = getBudgetAbortErr(ctx)
	if abortErr ~= nil then
		throwEntryError(tstate, entryDepth, ctx, meta.proto, abortErr)
	elseif checkCallLimit(tstate, ctx, entryDepth + 1, true) then
		throwEntryError(tstate, entryDepth, ctx, meta.proto, stackOverflowMsg(ctx))
	end
	local isHostReentry = entryDepth > 0
	if isHostReentry and tstate.hostReentryDepth >= 64 then
		error(formatVmError(tstate, entryDepth, stackOverflowMsg(ctx), false), 0)
	end
	pushEntryFrame(tstate, meta, meta.closure :: (...any) -> ...any, ...)
	if isHostReentry then
		tstate.hostReentryDepth += 1
	end
	local ok, r1, r2, overrideErr = runLoopRecovering(tstate, entryDepth)
	if isHostReentry then
		tstate.hostReentryDepth -= 1
	end
	if ok then
		return unpackEntryResults(tstate, r1, r2)
	end
	local topIdx = findNearestLuaFrame(tstate)
	local formatted = if overrideErr ~= nil
		then overrideErr
		elseif topIdx >= 1 then formatVmError(tstate, topIdx, r1, entryDepth > 0)
		else r1
	if tstate.xpcallCaptureDepth > 0 then
		captureXpcallSnapshot(tstate, entryDepth)
	end
	if entryDepth == 0 and tstate.depth > 0 then
		RuntimeEnv.recordDeadSnapshot(coroutine.running(), tstate)
	end
	unwindFrames(tstate, entryDepth)
	error(formatted, 0)
end

local function vmXpcall(fn: any, errHandler: any, ...: any): (boolean, ...any)
	if type(errHandler) ~= "function" then
		hostError(
			if errHandler == nil and select("#", ...) == 0
				then "missing argument #2 to 'xpcall' (function expected)"
				else "invalid argument #2 to 'xpcall' (function expected, got " .. typeofFn(errHandler) .. ")",
			2
		)
	end
	errHandler = wrapExtractedValue(errHandler, nil)
	local meta = if fn ~= nil then closureMeta[fn] else nil
	local activeTs = if not meta then RuntimeEnv.getActiveThreadState(coroutine.running()) else nil
	local activeTopIdx = if activeTs then findNearestLuaFrame(activeTs) else 0
	if not meta then
		if not activeTs or activeTopIdx < 1 then
			return hostXpcall(fn, errHandler, ...)
		end
		local wr = activeTs.fMeta[activeTopIdx].ctx.resourceLimitWrappers
		fn, errHandler = wrapExtractedValue(fn, wr), wrapExtractedValue(errHandler, wr)
		meta = if fn ~= nil then closureMeta[fn] else nil
	end
	local tstate = activeTs or RuntimeEnv.getThreadState()
	local entryDepth = tstate.depth
	local callerCtx = if entryDepth >= 1
			and not tstate.fIsCFrame[entryDepth]
			and tstate.fMeta[entryDepth] ~= nil
		then tstate.fMeta[entryDepth].ctx
		else nil
	local ctx = if meta ~= nil then meta.ctx else tstate.fMeta[activeTopIdx].ctx
	local checkCtx = callerCtx or ctx
	errHandler = wrapExtractedValue(
		errHandler,
		ctx.resourceLimitWrappers or (if callerCtx then callerCtx.resourceLimitWrappers else nil)
	)
	local headroom = if ctx.effectiveCallLimit < math.huge
		then math.max(16, math.floor(ctx.effectiveCallLimit / 8))
		else 16
	local function callHandler(formatted: any): (any, unknown)
		local prevH = tstate.callLimitHeadroom
		if headroom > prevH then
			tstate.callLimitHeadroom = headroom
		end
		local hOk, hRes = pcall(errHandler, formatted)
		tstate.callLimitHeadroom = prevH
		if not hOk then
			local ab = getBudgetAbortErr(checkCtx)
			return if ab ~= nil then ab else "error in error handling", ab
		end
		return hRes, nil
	end

	if meta ~= nil then
		local preAbort = getBudgetAbortErr(ctx)
		if preAbort ~= nil then
			error(preAbort, 0)
		end
		local earlyErr: unknown = if checkCallLimit(tstate, ctx, entryDepth + 1, true)
			then stackOverflowMsg(ctx)
			else nil
		if earlyErr == nil then
			local pushOk, pushErr = pcall(pushEntryFrame, tstate, meta, fn, ...)
			if not pushOk then
				unwindFrames(tstate, entryDepth)
				local pAbort = getBudgetAbortErr(ctx) or getBudgetAbortErr(checkCtx)
				if pAbort ~= nil then
					error(pAbort, 0)
				end
				earlyErr = pushErr
			end
		end
		if earlyErr ~= nil then
			local topIdx = findNearestLuaFrame(tstate, entryDepth)
			local hRes, hAbort = callHandler(
				if topIdx >= 1
					then formatVmError(tstate, topIdx, earlyErr, false)
					else string.format("%s:%d: %s", ctx.shortSrc, meta.proto.linedefined or 0, tostring(earlyErr))
			)
			clearErrorState()
			if hAbort ~= nil then
				error(hAbort, 0)
			end
			return false, hRes
		end
	end

	local prevCap, prevSnap, prevIns =
		tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth
	tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth, tstate.xpcallCaptureDepth = nil, 0, prevCap + 1
	local abortedErr: unknown = nil
	local function wrappedHandler(rawErr: any)
		local ctxAbort = getBudgetAbortErr(ctx)
		if
			ctxAbort ~= nil
			and (meta == nil or callerCtx == nil or callerCtx == ctx or getBudgetAbortErr(callerCtx) ~= nil)
		then
			abortedErr = ctxAbort
			return ctxAbort
		end
		local activeTop = findNearestLuaFrame(tstate)
		local hRes, hAbort =
			callHandler(if activeTop >= 1 then formatVmError(tstate, activeTop, rawErr, false) else rawErr)
		abortedErr = hAbort or abortedErr
		return hRes
	end
	local results: { [number]: any, n: number }
	if meta ~= nil then
		results = table.pack(xpcall(function(): ...unknown
			local ok, r1, r2, overrideErr = runLoopRecovering(tstate, entryDepth)
			if ok then
				return unpackEntryResults(tstate, r1, r2)
			end
			error(if overrideErr ~= nil then overrideErr else r1, 0)
		end, wrappedHandler))
	else
		local innerCd = if type(fn) == "function" then pushCFrame(tstate, fn, nil) else 0
		results = table.pack(hostXpcall(fn, wrappedHandler, ...))
		if innerCd > 0 then
			popCFrame(tstate, entryDepth, innerCd)
		end
	end
	tstate.xpcallCaptureDepth, tstate.xpcallSnapshot, tstate.xpcallSnapshotInsertDepth = prevCap, prevSnap, prevIns
	clearErrorState()
	if abortedErr ~= nil or not results[1] then
		if meta ~= nil then
			unwindFrames(tstate, entryDepth)
		end
		if abortedErr ~= nil then
			error(abortedErr, 0)
		end
		return false, results[2]
	end
	return true, table.unpack(results, 2, results.n)
end

RuntimeEnv.registerXpcall(vmXpcall)
RuntimeEnv.registerUnwindFrames(unwindFrames)

local RL_KEYS =
	string.split("maxStringLength maxTableSize maxBufferSize maxPatternLength maxPatternSteps maxMemoryBytes", " ")
local CLONE_OPTS =
	"instructionLimit:insnLimit callLimit:callLimit timeout:timeout interruptInterval:interruptInterval interrupt:interrupt getGlobal:getGlobal setGlobal:setGlobal safeEnv:safeEnvOpt onCall:onCall onReturn:onReturn onLine:onLine onBreak:onBreak"

local function cloneFunction(
	fn: (...any) -> ...any,
	newEnv: { [any]: any }?,
	loadOpts: LoadOptions?
): ((...any) -> ...any)?
	if newEnv ~= nil and type(newEnv) ~= "table" then
		RuntimeEnv.argError("cloneFunction newEnv must be a table", 2)
	elseif loadOpts ~= nil then
		if type(loadOpts) ~= "table" then
			RuntimeEnv.argError("cloneFunction loadOptions must be a table", 2)
		end
		RuntimeEnv.validateLoadOptions(loadOpts, 3)
	end
	local meta = if type(fn) == "function" then closureMeta[fn] else nil
	if not meta then
		return nil
	end
	local origCtx, upvals = meta.ctx, if #meta.upvals == 0 then EMPTY_UPVALS else table.clone(meta.upvals)
	if
		newEnv == nil
		and loadOpts == nil
		and not origCtx.isGuarded
		and origCtx.getGlobal == nil
		and origCtx.setGlobal == nil
	then
		return instantiateClosure(origCtx, meta.proto, upvals, meta.env)
	end
	local optEnv = if loadOpts ~= nil then loadOpts.env else nil
	if optEnv ~= nil and type(optEnv) ~= "table" then
		RuntimeEnv.argError("invalid env table", 2)
	end
	local env, mergedRl: any =
		if newEnv ~= nil then newEnv else (optEnv or meta.env), if loadOpts ~= nil then loadOpts.resourceLimits else nil
	if mergedRl == nil then
		local origRl: any, envRl: any = origCtx.resourceLimits, RuntimeEnv.envResourceLimits[env]
		if envRl == nil or origRl == nil or origRl == envRl then
			mergedRl = envRl or origRl
		else
			local m: { [string]: number? } = {}
			for _, k in RL_KEYS do
				local a, b = origRl[k], envRl[k]
				m[k] = if a ~= nil and b ~= nil then math.min(a, b) else (a or b)
			end
			mergedRl = table.freeze(m)
		end
	end
	local resolvedOpts: { [string]: any } = { resourceLimits = mergedRl }
	for optK, ctxK in string.gmatch(CLONE_OPTS, "(%w+):(%w+)") do
		local ov = if loadOpts ~= nil then (loadOpts :: any)[optK] else nil
		resolvedOpts[optK] = if ov ~= nil then ov else (origCtx :: any)[ctxK]
	end
	local typedOpts = resolvedOpts :: LoadOptions
	local newCtx = RuntimeEnv.createModuleContext(
		origCtx.protos,
		origCtx.templates,
		if loadOpts ~= nil and loadOpts.name ~= nil then RuntimeEnv.formatChunkSrc(loadOpts.name) else origCtx.shortSrc,
		env,
		RuntimeEnv.computeSafeRootsMask(env, typedOpts),
		(newEnv ~= nil or optEnv ~= nil) or origCtx.needsHostWrappers or (typedOpts.getGlobal ~= nil),
		typedOpts
	)
	local protoIdx = meta.proto.id + 1
	local tmpl = newCtx.templates[protoIdx] or Verifier.predecodeProtoTemplate(meta.proto)
	newCtx.templates[protoIdx], newCtx.predecoded[protoIdx] =
		tmpl, Verifier.instantiatePredecoded(tmpl, meta.proto, env, newCtx.safeRootsMask)
	return instantiateClosure(newCtx, meta.proto, upvals, env)
end

return table.freeze({
	EMPTY_UPVALS = EMPTY_UPVALS,
	instantiateClosure = instantiateClosure,
	cloneFunction = cloneFunction,
})
