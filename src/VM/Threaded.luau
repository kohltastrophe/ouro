--!strict
--!native
--!optimize 2
-- Block-threaded closure VM engine with pooled flat frames, policy-epoch specialization,
-- unboxed immutable upvalues, arity-specialized calls, and lazy host-loop lowering.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local HostEnv = require("./HostEnv")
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

export type Stack = { [number]: any }
export type Operation = (stack: Stack, ts: ThreadState) -> any
export type CompiledProto = {
	entry: Operation,
	opsByPc: { [number]: Operation },
	epoch: number,
	env: { [any]: any },
	isGuarded: boolean,
	hasLimits: boolean,
	hasOpenTop: boolean,
	needsZero: boolean,
	maxstacksize: number,
	numparams: number,
	isvararg: boolean,
	pdata: PredecodedProto,
}

local VOP = RuntimeEnv.VOP
local VOP_ADD, VOP_SUB, VOP_MUL, VOP_MOD = VOP.ADD, VOP.SUB, VOP.MUL, VOP.MOD
local VOP_DIV, VOP_POW, VOP_IDIV = VOP.DIV, VOP.POW, VOP.IDIV

local cachedFastcalls: any = nil
local inextFn: any = nil

local function getFastcalls(): any
	if cachedFastcalls == nil then
		local fc = require("./Fastcalls")
		cachedFastcalls = fc
		inextFn = fc.inext
		RuntimeEnv.registerVmChunkPrefix(fc.chunkPrefix)
	end
	return cachedFastcalls
end

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local closureMeta, findNearestLuaFrame = RuntimeEnv.closureMeta, RuntimeEnv.findNearestLuaFrame
local wrapExtractedValue, chargeMemory, getBudgetAbortErr =
	RuntimeEnv.wrapExtractedValue, RuntimeEnv.chargeMemory, RuntimeEnv.getBudgetAbortErr
local hostError, vmError, hostPcall, getLineForPc =
	RuntimeEnv.hostError, RuntimeEnv.vmError, RuntimeEnv.hostPcall, RuntimeEnv.getLineForPc
local addActiveCall, lockedMetaMap = RuntimeEnv.addActiveCall, RuntimeEnv.lockedMetaMap
local formatVmError, markEnvNeedsHostWrappers = RuntimeEnv.formatVmError, RuntimeEnv.markEnvNeedsHostWrappers
local clearErrorState = RuntimeEnv.clearErrorState

local EMPTY_UPVALS: { any } = table.freeze({}) :: any
local EMPTY_VARARGS: { [number]: any } = table.freeze({}) :: any
local MAX_ACTIVE_STACK_SLOTS = 1_000_000
local SWITCH: any = table.freeze({})

local BINARY_MM: { [number]: string } = {
	[VOP_ADD] = "__add",
	[VOP_SUB] = "__sub",
	[VOP_MUL] = "__mul",
	[VOP_DIV] = "__div",
	[VOP_MOD] = "__mod",
	[VOP_POW] = "__pow",
	[VOP_IDIV] = "__idiv",
}

-- Lazy submodule loaders so cold_require skips Dispatch / DispatchGuarded / LoopKernels until needed.
local cachedDispatch: any = nil
local cachedGuarded: any = nil
local cachedLoopKernels: any = nil
local getCold: () -> any
local coldHooks: any
local unwindFrames: (ts: ThreadState, targetDepth: number, co: thread?) -> ()
local deliverPcallError: (ts: ThreadState, pcallDepth: number, formattedErr: unknown) -> number

local function getDispatch(): any
	if cachedDispatch == nil then
		cachedDispatch = require("./Dispatch")
	end
	return cachedDispatch
end

local function getGuarded(): any
	if cachedGuarded == nil then
		local g = require("./DispatchGuarded")
		g.init(unwindFrames :: any, deliverPcallError :: any)
		cachedGuarded = g
	end
	return cachedGuarded
end

local function getLoopKernels(): any
	if cachedLoopKernels == nil then
		local lk = require("./LoopKernels")
		cachedLoopKernels = lk
	end
	return cachedLoopKernels
end

local function shouldUseBytecode(ctx: ModuleContext): boolean
	return ctx.hasLineHook or ctx.onBreak ~= nil or ctx.coverage ~= nil
end

local function stackOverflowMsg(ctx: ModuleContext): string
	return if ctx.callLimit ~= nil then "call stack overflow" else "stack overflow"
end

local function checkCallLimit(ts: ThreadState, ctx: ModuleContext, newDepth: number, isEntry: boolean?): boolean
	local effLimit = ctx.effectiveCallLimit
	if newDepth > effLimit + ts.callLimitHeadroom then
		return true
	elseif ctx.callLimit ~= nil and ctx.activeCallCount >= effLimit + (if isEntry then 0 else ts.callLimitHeadroom) then
		return RuntimeEnv.getActiveCalls(ctx) >= effLimit + (if isEntry then 0 else ts.callLimitHeadroom)
	end
	return false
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

local computeModuleUpvalMutability = RuntimeEnv.computeModuleUpvalMutability

local function getOpenUpval(ts: ThreadState, depth: number, reg: number): Upval
	local regs = ts.fOpenUvRegs[depth]
	local objs = ts.fOpenUvObjs[depth]
	local count = ts.fOpenUvCount[depth] or 0
	local regsTbl: { number }
	local objsTbl: { Upval }
	if regs == nil or objs == nil then
		regsTbl, objsTbl = {}, {}
		ts.fOpenUvRegs[depth], ts.fOpenUvObjs[depth], ts.fOpenUvCount[depth] = regsTbl, objsTbl, 0
	else
		regsTbl, objsTbl = regs, objs
		for i = 1, count do
			if regsTbl[i] == reg then
				return objsTbl[i]
			end
		end
	end
	local uv: Upval = { ts.fStack[depth], reg }
	count += 1
	regsTbl[count], objsTbl[count], ts.fOpenUvCount[depth], ts.fHasOpenUv[depth] = reg, uv, count, true
	return uv
end

local function closeUpvals(ts: ThreadState, depth: number, fromReg: number)
	local count = ts.fOpenUvCount[depth] or 0
	if count == 0 then
		ts.fHasOpenUv[depth] = false
		return
	end
	local regs, objs, stack = ts.fOpenUvRegs[depth] :: { number }, ts.fOpenUvObjs[depth] :: { Upval }, ts.fStack[depth]
	local writeIdx = 0
	for i = 1, count do
		local reg, uv = regs[i], objs[i]
		if reg >= fromReg then
			uv[3], uv[1], uv[2] = stack[reg], uv, 3
		else
			writeIdx += 1
			regs[writeIdx], objs[writeIdx] = reg, uv
		end
	end
	for i = writeIdx + 1, count do
		regs[i], objs[i] = nil :: any, nil :: any
	end
	ts.fOpenUvCount[depth], ts.fHasOpenUv[depth] = writeIdx, writeIdx > 0
end

local function acquireDepthStack(ts: ThreadState, depth: number, maxstack: number, needsZero: boolean): Stack
	local stack = ts.fStack[depth]
	if stack == nil or (ts.fStackCap[depth] or 0) < maxstack then
		local cap = if maxstack <= 16 then 16 elseif maxstack <= 32 then 32 else maxstack
		stack = table.create(cap)
		ts.fStack[depth], ts.fStackCap[depth] = stack, cap
		ts.fIsCFrame[depth], ts.fIsPcall[depth], ts.fHasOpenUv[depth], ts.fNvarargs[depth], ts.fOpenUvCount[depth] =
			false, false, false, 0, 0
	elseif needsZero then
		table.clear(stack)
	end
	return stack
end

local function acquireVarargsBuf(ts: ThreadState, depth: number, nvarargs: number): Stack
	local buf = ts.fVarargsBuf[depth]
	if buf == nil or (ts.fVarargsCap[depth] or 0) < nvarargs then
		local cap = if nvarargs < 8 then 8 else nvarargs
		buf = table.create(cap)
		ts.fVarargsBuf[depth], ts.fVarargsCap[depth] = buf, cap
	end
	return buf :: Stack
end

local function clearDirtyStacks(ts: ThreadState, fromDepth: number)
	local top = ts.maxDirtyDepth
	for d = fromDepth, top do
		local st = ts.fStack[d]
		if st ~= nil then
			table.clear(st)
		end
	end
	ts.maxDirtyDepth = fromDepth - 1
end

local function clearFrameVarargs(ts: ThreadState, d: number)
	local va = ts.fVarargs[d]
	if va ~= EMPTY_VARARGS then
		if va == ts.fVarargsBuf[d] then
			table.clear(va)
		end
		ts.fVarargs[d], ts.fNvarargs[d] = EMPTY_VARARGS, 0
	end
end

local function popCFrame(ts: ThreadState, targetDepth: number, cDepth: number)
	local savedPcall, savedXp, savedSnap, savedIns =
		ts.fSavedPcallDepth[cDepth],
		ts.fSavedXpcallDepth[cDepth],
		ts.fSavedXpcallSnap[cDepth],
		ts.fSavedXpcallIns[cDepth]
	ts.fIsCFrame[cDepth], ts.fCFunc[cDepth], ts.fCName[cDepth], ts.fSavedPcallDepth[cDepth] = false, nil, nil, nil
	ts.fSavedXpcallDepth[cDepth], ts.fSavedXpcallSnap[cDepth], ts.fSavedXpcallIns[cDepth] = nil, nil, nil
	ts.depth = targetDepth
	if savedPcall ~= nil then
		ts.pcallDepth = savedPcall
	end
	if savedXp ~= nil then
		ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth = savedXp, savedSnap, savedIns or 0
	end
end

local function pushCFrame(ts: ThreadState, fn: any, cName: string?): number
	local d = ts.depth + 1
	ts.depth, ts.fIsCFrame[d], ts.fCFunc[d], ts.fCName[d], ts.fIsPcall[d] = d, true, fn, cName or false, false
	return d
end

local function releaseTopFrame(ts: ThreadState, co: thread?)
	local d = ts.depth
	if ts.fIsCFrame[d] then
		popCFrame(ts, d - 1, d)
		return
	end
	local fmeta, slots = ts.fMeta[d], ts.fStackSlots[d]
	if
		d <= 1
		or slots > 16
		or (fmeta ~= nil and fmeta.pdata ~= nil and (fmeta.pdata :: PredecodedProto).hasOpenTop)
	then
		table.clear(ts.fStack[d])
	end
	if fmeta ~= nil and fmeta.ctx.callLimit ~= nil then
		addActiveCall(fmeta.ctx, co or ts.thread, -1)
	end
	ts.activeStackSlots -= slots
	ts.fStackSlots[d], ts.depth = 0, d - 1
	if d - 1 <= 0 then
		ts.threadEnv = nil
		clearDirtyStacks(ts, 1)
	end
	ts.fMeta[d], ts.fClosure[d], ts.fHasOpenUv[d], ts.fIsCFrame[d], ts.fIsPcall[d], ts.fRetCont[d] =
		nil :: any, nil, false, false, false, nil
	if ts.fNvarargs[d] > 0 then
		clearFrameVarargs(ts, d)
	end
end

function unwindFrames(ts: ThreadState, targetDepth: number, co: thread?)
	while ts.depth > targetDepth do
		local d = ts.depth
		if not ts.fIsCFrame[d] and ts.fHasOpenUv[d] then
			closeUpvals(ts, d, 1)
		end
		releaseTopFrame(ts, co)
	end
	if targetDepth <= 0 then
		clearDirtyStacks(ts, 1)
	end
end

function deliverPcallError(ts: ThreadState, pcallDepth: number, formattedErr: unknown): number
	local callerDepth = pcallDepth - 1
	local callerStack, ca, cn = ts.fStack[callerDepth], ts.fCallA[callerDepth], ts.fCallNRes[callerDepth]
	popCFrame(ts, callerDepth, pcallDepth)
	ts.fPc[callerDepth] = ts.fRetPc[callerDepth]
	if cn < 0 then
		callerStack[ca], callerStack[ca + 1], ts.fTop[callerDepth] = false, formattedErr, ca + 2
	else
		if cn >= 1 then
			callerStack[ca] = false
		end
		if cn >= 2 then
			callerStack[ca + 1] = formattedErr
		end
		for i = 2, cn - 1 do
			callerStack[ca + i] = nil
		end
	end
	return callerDepth
end

local function wrapVal(ctx: ModuleContext, v: any, wr: { [unknown]: unknown }?, markTable: boolean): any
	local t = type(v)
	if t == "function" or t == "table" then
		if markTable and t == "table" and not ctx.needsHostWrappers then
			ctx.needsHostWrappers = true
			ctx.policyEpoch += 1
			markEnvNeedsHostWrappers(ctx.env)
		end
		return wrapExtractedValue(v, wr)
	elseif markTable and t == "userdata" and not ctx.needsHostWrappers then
		ctx.needsHostWrappers = true
		ctx.policyEpoch += 1
		markEnvNeedsHostWrappers(ctx.env)
	end
	return v
end

local invokeClosure: (meta: ClosureMeta, ...any) -> ...any
local getCompiledProto: (ctx: ModuleContext, proto: Proto, env: { [any]: any }) -> CompiledProto

local function instantiateClosure(
	ctx: ModuleContext,
	proto: Proto,
	upvals: { any },
	env: { [any]: any },
	upvalMutable: { boolean }?
): (...any) -> ...any
	local meta: ClosureMeta = {
		ctx = ctx,
		proto = proto,
		pdata = ctx.predecoded[proto.id + 1],
		tproto = if env == ctx.env then ctx.threadedProtos[proto.id + 1] else nil,
		upvals = upvals,
		upvalMutable = upvalMutable,
		env = env,
		closure = nil,
	}
	local function fn(...: any): ...any
		return invokeClosure(meta, ...)
	end
	meta.closure = fn
	closureMeta[fn] = meta
	return fn
end

local function initFrame(
	ts: ThreadState,
	meta: ClosureMeta,
	fn: (...any) -> ...any,
	varargs: Stack,
	nvarargs: number,
	numparams: number
): number
	local ctx, proto, d = meta.ctx, meta.proto, ts.depth + 1
	local slots = proto.maxstacksize + nvarargs
	ts.depth, ts.activeStackSlots = d, ts.activeStackSlots + slots
	if d > ts.maxDirtyDepth then
		ts.maxDirtyDepth = d
	end
	ts.fStackSlots[d], ts.fMeta[d], ts.fClosure[d], ts.fPc[d] = slots, meta, fn, 1
	ts.fTop[d], ts.fHasOpenUv[d], ts.fIsCFrame[d], ts.fIsPcall[d] = numparams + 1, false, false, false
	ts.fVarargs[d], ts.fNvarargs[d], ts.fLastLine[d], ts.fRetCont[d] = varargs, nvarargs, 0, nil
	if ctx.callLimit ~= nil then
		addActiveCall(ctx, ts.thread, 1)
	end
	return d
end

local function pushFrameWithArgs(
	ts: ThreadState,
	meta: ClosureMeta,
	fn: (...any) -> ...any,
	src: Stack?,
	argStart: number,
	callArgs: number,
	wrapArgs: boolean
): number
	local ctx, proto, newDepth = meta.ctx, meta.proto, ts.depth + 1
	local pdata = meta.pdata or getPredecoded(ctx, proto)
	meta.pdata = pdata
	local numparams = proto.numparams
	local nvarargs = if proto.isvararg and callArgs > numparams then callArgs - numparams else 0
	local frameSlots = proto.maxstacksize + nvarargs
	if ts.activeStackSlots + frameSlots > MAX_ACTIVE_STACK_SLOTS then
		error(if nvarargs > 0 or frameSlots > 255 then "too many results to unpack" else "call stack overflow", 0)
	end
	local calleeStack = acquireDepthStack(ts, newDepth, proto.maxstacksize, pdata.needsZero)
	local copyParams, wr =
		if callArgs < numparams then callArgs else numparams, if wrapArgs then ctx.resourceLimitWrappers else nil
	for i = 0, copyParams - 1 do
		local v = (src :: Stack)[argStart + i]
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
		varargs = acquireVarargsBuf(ts, newDepth, nvarargs)
		for i = 0, nvarargs - 1 do
			local v = (src :: Stack)[argStart + numparams + i]
			varargs[i + 1] = if wrapArgs then wrapVal(ctx, v, wr, true) else v
		end
	end
	return initFrame(ts, meta, fn, varargs, nvarargs, numparams)
end

-- Sync budget when switching contexts across calls/returns.
local function switchCtxBudget(oldCtx: ModuleContext, newCtx: ModuleContext, ts: ThreadState, saveOld: boolean)
	if saveOld and oldCtx.hasLimits then
		oldCtx.insnCount = ts.ic
	end
	if newCtx.hasLimits then
		ts.ic = newCtx.insnCount
		ts.thr = getGuarded().computeCheckThreshold(newCtx)
	else
		ts.ic = 0
		ts.thr = math.huge
	end
end

-- Check and recompile if policyEpoch or env changed; returns fresh op at targetPc.
local function recompileAtPc(ctx: ModuleContext, meta: ClosureMeta, pc: number): Operation
	local tp = getCompiledProto(ctx, meta.proto, meta.env)
	meta.tproto = tp
	return tp.opsByPc[pc]
end

-- Execute a callee whose context requires bytecode fallback (onLine / onBreak / coverage).
local function runBytecodeSubframe(
	ts: ThreadState,
	callerDepth: number,
	isPcallWrap: boolean,
	calleeCtx: ModuleContext
): Operation?
	local disp = getDispatch()
	local subEntry = if isPcallWrap then callerDepth + 1 else callerDepth
	local ok, r1, r2, overrideErr = disp.runLoopRecovering(ts, subEntry)
	if not ok then
		error(if overrideErr ~= nil then overrideErr else r1, 0)
	end
	local callerStack = ts.fStack[callerDepth]
	local ca, cn = ts.fCallA[callerDepth], ts.fCallNRes[callerDepth]
	local nret = ts.entryRetCount
	if nret > 2 then
		r1, r2 = ts.entryRets[1], ts.entryRets[2]
	end
	if isPcallWrap then
		local pd = callerDepth + 1
		ts.pcallDepth = ts.fSavedPcallDepth[pd] or 0
		ts.fIsCFrame[pd], ts.fIsPcall[pd], ts.fCFunc[pd], ts.fCName[pd] = false, false, nil, nil
		ts.depth = callerDepth
		if cn < 0 then
			callerStack[ca] = true
			if nret >= 1 then
				callerStack[ca + 1] = r1
			end
			if nret >= 2 then
				callerStack[ca + 2] = r2
			end
			if nret > 2 then
				local rets = ts.entryRets
				for i = 3, nret do
					callerStack[ca + i] = rets[i]
				end
			end
			ts.fTop[callerDepth] = ca + 1 + nret
		else
			if cn >= 1 then
				callerStack[ca] = true
			end
			if cn >= 2 then
				callerStack[ca + 1] = if nret >= 1 then r1 else nil
			end
			if cn >= 3 then
				callerStack[ca + 2] = if nret >= 2 then r2 else nil
			end
			if cn > 3 then
				local rets = ts.entryRets
				for i = 4, cn do
					callerStack[ca + i - 1] = if i - 1 <= nret then rets[i - 1] else nil
				end
			end
		end
	elseif cn < 0 then
		if nret >= 1 then
			callerStack[ca] = r1
		end
		if nret >= 2 then
			callerStack[ca + 1] = r2
		end
		if nret > 2 then
			local rets = ts.entryRets
			for i = 3, nret do
				callerStack[ca + i - 1] = rets[i]
			end
		end
		ts.fTop[callerDepth] = ca + nret
	else
		if cn >= 1 then
			callerStack[ca] = if nret >= 1 then r1 else nil
		end
		if cn >= 2 then
			callerStack[ca + 1] = if nret >= 2 then r2 else nil
		end
		if cn > 2 then
			local rets = ts.entryRets
			for i = 3, cn do
				callerStack[ca + i - 1] = if i <= nret then rets[i] else nil
			end
		end
	end
	local callerMeta = ts.fMeta[callerDepth]
	local callerCtx = callerMeta.ctx
	if calleeCtx ~= callerCtx and calleeCtx.needsHostWrappers and not callerCtx.needsHostWrappers then
		callerCtx.needsHostWrappers = true
		callerCtx.policyEpoch += 1
		markEnvNeedsHostWrappers(callerCtx.env)
	end
	if callerCtx.hasLimits then
		ts.ic = callerCtx.insnCount
		ts.thr = getGuarded().computeCheckThreshold(callerCtx)
	end
	ts.curStack = callerStack
	local tp = callerMeta.tproto :: CompiledProto?
	if tp == nil or tp.epoch ~= callerCtx.policyEpoch or tp.env ~= callerMeta.env then
		tp = getCompiledProto(callerCtx, callerMeta.proto, callerMeta.env)
		callerMeta.tproto = tp
		ts.nextOp = (tp :: CompiledProto).opsByPc[ts.fRetPc[callerDepth]]
	else
		ts.nextOp = ts.fRetCont[callerDepth]
	end
	return SWITCH
end

-- Push an in-VM callee frame onto ts and transition trampoline to callee's entry op.
local function pushThreadedCallee(
	ts: ThreadState,
	callerDepth: number,
	callerStack: Stack,
	callerCtx: ModuleContext,
	pc: number,
	retPc: number,
	retCont: Operation,
	callA: number,
	callNRes: number,
	argStart: number,
	callArgs: number,
	fn: (...any) -> ...any,
	calleeMeta: ClosureMeta,
	isPcallWrap: boolean
): Operation?
	local calleeCtx = calleeMeta.ctx
	if calleeCtx.interrupted or calleeCtx.budgetAbortErr ~= nil then
		ts.fPc[callerDepth] = pc
		error(calleeCtx.budgetAbortErr or "execution interrupted", 0)
	elseif callerCtx.interrupted or callerCtx.budgetAbortErr ~= nil then
		ts.fPc[callerDepth] = pc
		error(callerCtx.budgetAbortErr or "execution interrupted", 0)
	end
	local baseNd = callerDepth + (if isPcallWrap then 2 else 1)
	if checkCallLimit(ts, calleeCtx, baseNd) or (calleeCtx ~= callerCtx and checkCallLimit(ts, callerCtx, baseNd)) then
		ts.fPc[callerDepth] = pc
		if callerCtx.hasLimits then
			callerCtx.insnCount = ts.ic
		end
		error(
			if callerCtx.callLimit ~= nil or calleeCtx.callLimit ~= nil then "call stack overflow" else "stack overflow",
			0
		)
	end
	if calleeCtx ~= callerCtx and callerCtx.needsHostWrappers and not calleeCtx.needsHostWrappers then
		calleeCtx.needsHostWrappers = true
		calleeCtx.policyEpoch += 1
		markEnvNeedsHostWrappers(calleeCtx.env)
	end
	local calleeProto = calleeMeta.proto
	local maxstack = calleeProto.maxstacksize
	local numparams = calleeProto.numparams
	local nvarargs = if calleeProto.isvararg and callArgs > numparams then callArgs - numparams else 0
	local frameSlots = maxstack + nvarargs
	if ts.activeStackSlots + frameSlots > MAX_ACTIVE_STACK_SLOTS then
		ts.fPc[callerDepth] = pc
		if callerCtx.hasLimits then
			callerCtx.insnCount = ts.ic
		end
		error(if nvarargs > 0 or frameSlots > 255 then "too many results to unpack" else "call stack overflow", 0)
	end

	-- Save caller return info
	ts.fPc[callerDepth], ts.fRetPc[callerDepth], ts.fCallA[callerDepth], ts.fCallNRes[callerDepth], ts.fRetCont[callerDepth] =
		pc, retPc, callA, callNRes, retCont

	local nd: number
	if isPcallWrap then
		local pd = callerDepth + 1
		ts.depth, ts.fIsCFrame[pd], ts.fCFunc[pd], ts.fCName[pd], ts.fIsPcall[pd] = pd, true, hostPcall, "pcall", true
		ts.fSavedPcallDepth[pd], ts.pcallDepth = ts.pcallDepth, ts.pcallDepth + 1
		nd = pd + 1
	else
		nd = callerDepth + 1
	end

	if shouldUseBytecode(calleeCtx) then
		pushFrameWithArgs(ts, calleeMeta, fn, callerStack, argStart, callArgs, false)
		if calleeCtx ~= callerCtx then
			switchCtxBudget(callerCtx, calleeCtx, ts, true)
		end
		return runBytecodeSubframe(ts, callerDepth, isPcallWrap, calleeCtx)
	end

	local tp: CompiledProto? = calleeMeta.tproto
	if tp == nil or tp.epoch ~= calleeCtx.policyEpoch or tp.env ~= calleeMeta.env then
		tp = getCompiledProto(calleeCtx, calleeProto, calleeMeta.env)
		calleeMeta.tproto = tp
	end
	local ctp = tp :: CompiledProto
	if calleeMeta.pdata == nil then
		calleeMeta.pdata = ctp.pdata
	end

	local calleeStack = acquireDepthStack(ts, nd, maxstack, ctp.needsZero)
	local copyParams = if callArgs < numparams then callArgs else numparams
	if copyParams == 1 then
		calleeStack[1] = callerStack[argStart]
	elseif copyParams == 2 then
		calleeStack[1], calleeStack[2] = callerStack[argStart], callerStack[argStart + 1]
	elseif copyParams == 3 then
		calleeStack[1], calleeStack[2], calleeStack[3] =
			callerStack[argStart], callerStack[argStart + 1], callerStack[argStart + 2]
	elseif copyParams > 3 then
		for i = 0, copyParams - 1 do
			calleeStack[i + 1] = callerStack[argStart + i]
		end
	end
	for i = copyParams + 1, numparams do
		calleeStack[i] = nil
	end
	local varargs = EMPTY_VARARGS
	if nvarargs > 0 then
		if calleeCtx.maxMemoryBytes ~= nil then
			chargeMemory(calleeCtx, nvarargs * 16)
		end
		varargs = acquireVarargsBuf(ts, nd, nvarargs)
		for i = 0, nvarargs - 1 do
			varargs[i + 1] = callerStack[argStart + numparams + i]
		end
	end

	ts.depth, ts.activeStackSlots = nd, ts.activeStackSlots + frameSlots
	if nd > ts.maxDirtyDepth then
		ts.maxDirtyDepth = nd
	end
	ts.fStackSlots[nd], ts.fMeta[nd], ts.fClosure[nd], ts.fPc[nd] = frameSlots, calleeMeta, fn, 1
	ts.fTop[nd], ts.fHasOpenUv[nd], ts.fIsCFrame[nd], ts.fIsPcall[nd] = numparams + 1, false, false, false
	ts.fVarargs[nd], ts.fNvarargs[nd], ts.fLastLine[nd], ts.fRetCont[nd] = varargs, nvarargs, 0, nil
	if calleeCtx.callLimit ~= nil then
		addActiveCall(calleeCtx, ts.thread, 1)
	end
	if calleeCtx ~= callerCtx then
		switchCtxBudget(callerCtx, calleeCtx, ts, true)
	end
	if calleeCtx.isGuarded and calleeCtx.hasDebugHooks then
		ts.ic, ts.thr = getGuarded().fireOnCallHook(calleeCtx, calleeMeta, nd, 1, ts.ic, ts.thr)
	end
	ts.curStack = calleeStack
	ts.nextOp = ctp.entry
	return SWITCH
end

-- Slow call path (host functions, __call metamethods, pcall/xpcall on non-VM functions, open-arg calls)
local function execCallFallback(
	ts: ThreadState,
	pc: number,
	retPc: number,
	retCont: Operation,
	a: number,
	b: number,
	nresults: number,
	compiledEpoch: number,
	compiledEnv: { [any]: any }
): Operation?
	local depth = ts.depth
	local meta = ts.fMeta[depth]
	local ctx = meta.ctx
	local stack = ts.fStack[depth]
	ts.fPc[depth] = pc
	if ctx.hasLimits then
		ctx.insnCount = ts.ic
	end

	local fn = stack[a]
	local wr = ctx.resourceLimitWrappers
	if ctx.needsHostWrappers and fn ~= nil then
		fn = wrapExtractedValue(fn, wr)
	end
	local calleeMeta = if fn ~= nil then closureMeta[fn] else nil
	local callArgs = if b == 0 then (ts.fTop[depth] - (a + 1)) else (b - 1)

	-- In-VM pcall fast path when host pcall is invoked directly
	if fn == hostPcall and callArgs >= 1 then
		local rawTarget = stack[a + 1]
		local argFn = if ctx.needsHostWrappers and rawTarget ~= nil
			then wrapExtractedValue(rawTarget, wr)
			else rawTarget
		local argMeta = if type(argFn) == "function" then closureMeta[argFn] else nil
		if argMeta ~= nil then
			return pushThreadedCallee(
				ts,
				depth,
				stack,
				ctx,
				pc,
				retPc,
				retCont,
				a,
				nresults,
				a + 2,
				callArgs - 1,
				argFn,
				argMeta,
				true
			)
		end
	end

	-- In-VM call (vararg, cross-context, open args)
	if calleeMeta ~= nil then
		return pushThreadedCallee(
			ts,
			depth,
			stack,
			ctx,
			pc,
			retPc,
			retCont,
			a,
			nresults,
			a + 1,
			callArgs,
			fn,
			calleeMeta,
			false
		)
	end

	-- Fast in-VM error() unwind when inside an active in-VM pcall (0 host C++ exceptions!)
	if
		(fn == hostError or fn == vmError)
		and ts.pcallDepth > 0
		and ts.xpcallCaptureDepth == 0
		and not ctx.hasDebugHooks
		and ctx.maxStringLength == nil
		and ctx.maxMemoryBytes == nil
		and callArgs <= 2
		and getBudgetAbortErr(ctx) == nil
	then
		local lvlOk = true
		local lvl = 1
		if callArgs == 2 then
			local rawLvl = stack[a + 2]
			if rawLvl == 0 or rawLvl == 1 then
				lvl = rawLvl
			elseif rawLvl ~= nil then
				lvlOk = false
			end
		end
		if lvlOk then
			local pcallDepth = 0
			for k = depth, ts.entryDepth + 1, -1 do
				if ts.fIsCFrame[k] then
					if ts.fIsPcall[k] then
						pcallDepth = k
					end
					break
				elseif ts.fMeta[k].ctx ~= ctx then
					break
				end
			end
			if pcallDepth > ts.entryDepth + 1 then
				local callerDepth = pcallDepth - 1
				local cm = ts.fMeta[callerDepth]
				if not ts.fIsCFrame[callerDepth] and cm ~= nil and cm.ctx == ctx then
					local msg: any = if callArgs >= 1 then stack[a + 1] else nil
					local out: any = msg
					if lvl == 1 and (type(msg) == "string" or type(msg) == "number") then
						local line = getLineForPc(meta.proto, pc)
						out = if line > 0
							then string.format("%s:%d: %s", ctx.shortSrc, line, tostring(msg))
							else tostring(msg)
					end
					unwindFrames(ts, pcallDepth)
					deliverPcallError(ts, pcallDepth, out)
					clearErrorState()
					ts.curStack = ts.fStack[callerDepth]
					local ctp = cm.tproto :: CompiledProto?
					if ctp ~= nil and ctp.epoch == ctx.policyEpoch and ctp.env == cm.env then
						ts.nextOp = ts.fRetCont[callerDepth]
					else
						ctp = getCompiledProto(ctx, cm.proto, cm.env)
						cm.tproto = ctp
						ts.nextOp = (ctp :: CompiledProto).opsByPc[ts.fRetPc[callerDepth]]
					end
					return SWITCH
				end
			end
		end
	end

	-- Host function / __call metamethod via Dispatch.execCall
	getDispatch().execCall(ts, depth, a, b, nresults)
	if ctx.hasLimits then
		ts.ic = ctx.insnCount
		ts.thr = getGuarded().computeCheckThreshold(ctx)
	end
	if ctx.isGuarded then
		local abortErr = getBudgetAbortErr(ctx)
		if abortErr ~= nil then
			error(abortErr, 0)
		end
	end
	if ctx.policyEpoch ~= compiledEpoch or meta.env ~= compiledEnv then
		return recompileAtPc(ctx, meta, retPc)
	end
	return retCont
end

-- Unpack and release top frame when returning from entryDepth + 1.
local function finishEntryReturn(ts: ThreadState, depth: number, stack: Stack, a: number, retB: number)
	local nret = if retB == 0 then (ts.fTop[depth] - a) else (retB - 1)
	ts.entryRetCount = nret
	if nret <= 0 then
		releaseTopFrame(ts)
		ts.nextOp = nil
		return
	elseif nret == 1 then
		local r1 = stack[a]
		releaseTopFrame(ts)
		ts.entryRets[1] = r1
		return
	elseif nret == 2 then
		local r1, r2 = stack[a], stack[a + 1]
		releaseTopFrame(ts)
		ts.entryRets[1], ts.entryRets[2] = r1, r2
		return
	end
	local rets = ts.entryRets
	for i = 1, nret do
		rets[i] = stack[a + i - 1]
	end
	releaseTopFrame(ts)
end

-- Common return helper for general/multi/open/pcall/cross-context returns.
local function execReturnGeneral(ts: ThreadState, stack: Stack, pc: number, a: number, retB: number): Operation?
	local depth = ts.depth
	local meta = ts.fMeta[depth]
	local ctx = meta.ctx
	if ctx.isGuarded and ctx.hasDebugHooks and ctx.onReturn then
		ts.fPc[depth] = pc
		if ctx.hasLimits then
			ctx.insnCount = ts.ic
		end
		ctx.onReturn(RuntimeEnv.buildDebugFrameInfo(meta, depth, pc))
		if ctx.hasLimits then
			ts.ic = ctx.insnCount
			ts.thr = getGuarded().computeCheckThreshold(ctx)
		end
	end
	if ts.fHasOpenUv[depth] then
		closeUpvals(ts, depth, 1)
	end
	if depth > ts.entryDepth + 1 then
		local callerDepth = depth - 1
		local isPcallReturn = ts.fIsCFrame[callerDepth] and ts.fIsPcall[callerDepth]
		if not ts.fIsCFrame[callerDepth] or isPcallReturn then
			local dstD = if isPcallReturn then callerDepth - 1 else callerDepth
			local callerStack = ts.fStack[dstD]
			local ca, cn = ts.fCallA[dstD], ts.fCallNRes[dstD]
			local nret = if retB == 0 then (ts.fTop[depth] - a) else (retB - 1)
			local dstStart, dstCap = ca, cn
			if isPcallReturn then
				if cn < 0 or cn >= 1 then
					callerStack[ca] = true
				end
				dstStart = ca + 1
				if cn >= 0 then
					dstCap = if cn > 0 then cn - 1 else 0
				end
			end
			if dstCap < 0 then
				for i = 0, nret - 1 do
					callerStack[dstStart + i] = stack[a + i]
				end
				ts.fTop[dstD] = dstStart + nret
			else
				local copyN = if nret < dstCap then nret else dstCap
				for i = 0, copyN - 1 do
					callerStack[dstStart + i] = stack[a + i]
				end
				for i = copyN, dstCap - 1 do
					callerStack[dstStart + i] = nil
				end
			end
			local slots = ts.fStackSlots[depth]
			local pdata = meta.pdata
			if slots > 16 or (pdata ~= nil and pdata.hasOpenTop) then
				table.clear(stack)
			end
			if ctx.isGuarded and ctx.callLimit ~= nil then
				addActiveCall(ctx, ts.thread, -1)
			end
			ts.activeStackSlots -= slots
			ts.fStackSlots[depth], ts.fMeta[depth], ts.fClosure[depth], ts.fRetCont[depth] = 0, nil :: any, nil, nil
			if ts.fNvarargs[depth] > 0 then
				clearFrameVarargs(ts, depth)
			end
			if isPcallReturn then
				popCFrame(ts, dstD, callerDepth)
			else
				ts.depth = dstD
			end
			local cm = ts.fMeta[dstD]
			local callerCtx = cm.ctx
			if callerCtx ~= ctx then
				if ctx.needsHostWrappers and not callerCtx.needsHostWrappers then
					callerCtx.needsHostWrappers = true
					callerCtx.policyEpoch += 1
					markEnvNeedsHostWrappers(callerCtx.env)
				end
				switchCtxBudget(ctx, callerCtx, ts, true)
			end
			ts.curStack = callerStack
			local ctp = cm.tproto :: CompiledProto?
			if ctp == nil or ctp.epoch ~= callerCtx.policyEpoch or ctp.env ~= cm.env then
				ctp = getCompiledProto(callerCtx, cm.proto, cm.env)
				cm.tproto = ctp
				ts.nextOp = (ctp :: CompiledProto).opsByPc[ts.fRetPc[dstD]]
			else
				ts.nextOp = ts.fRetCont[dstD]
			end
			return SWITCH
		end
	end
	if ctx.hasLimits then
		ctx.insnCount = ts.ic
	end
	finishEntryReturn(ts, depth, stack, a, retB)
	return nil
end

-- Fast inline binary metamethod dispatch (supports coroutine yielding across __add, etc.)
local function execBinarySlowOrMm(
	ts: ThreadState,
	pc: number,
	op: number,
	a: number,
	lhs: any,
	rhs: any,
	retPc: number,
	retCont: Operation,
	compiledEpoch: number,
	compiledEnv: { [any]: any }
): Operation?
	local depth = ts.depth
	local meta = ts.fMeta[depth]
	local ctx = meta.ctx
	local stack = ts.fStack[depth]
	local mmName = BINARY_MM[op]
	if mmName ~= nil then
		local mm: any = nil
		local lt = type(lhs)
		local delegateSlow = false
		if lt == "table" then
			local mt = lockedMetaMap[lhs] or getmetatable(lhs :: any)
			if type(mt) == "table" then
				mm = rawget(mt :: { [any]: any }, mmName)
			end
		elseif lt == "userdata" then
			local mt = RuntimeEnv.getInternalMetatable(lhs)
			if mt ~= nil then
				mm = rawget(mt, mmName)
			else
				delegateSlow = true
			end
		end
		if not delegateSlow and mm == nil and type(rhs) == "table" then
			local mt = lockedMetaMap[rhs] or getmetatable(rhs :: any)
			if type(mt) == "table" then
				mm = rawget(mt :: { [any]: any }, mmName)
			end
		end
		if mm ~= nil then
			local mmMeta = closureMeta[mm]
			if mmMeta ~= nil then
				-- Fast direct push onto pooled callee stack without MM_ARGS indirection!
				local mmCtx = mmMeta.ctx
				local nd = depth + 1
				if
					mmCtx == ctx
					and not mmMeta.proto.isvararg
					and not shouldUseBytecode(mmCtx)
					and not (ctx.isGuarded and checkCallLimit(ts, ctx, nd))
					and nd < 20000 + ts.callLimitHeadroom
				then
					local mmProto = mmMeta.proto
					local maxstack = mmProto.maxstacksize
					if ts.activeStackSlots + maxstack <= MAX_ACTIVE_STACK_SLOTS then
						local tp: CompiledProto? = mmMeta.tproto
						if tp == nil or tp.epoch ~= ctx.policyEpoch or tp.env ~= mmMeta.env then
							tp = getCompiledProto(ctx, mmProto, mmMeta.env)
							mmMeta.tproto = tp
						end
						local ctp = tp :: CompiledProto
						if mmMeta.pdata == nil then
							mmMeta.pdata = ctp.pdata
						end
						ts.fPc[depth], ts.fRetPc[depth], ts.fCallA[depth], ts.fCallNRes[depth], ts.fRetCont[depth] =
							pc, retPc, a, 1, retCont
						local calleeStack = ts.fStack[nd]
						if calleeStack == nil or (ts.fStackCap[nd] or 0) < maxstack then
							local cap = if maxstack <= 16 then 16 elseif maxstack <= 32 then 32 else maxstack
							calleeStack = table.create(cap)
							ts.fStack[nd], ts.fStackCap[nd] = calleeStack, cap
							ts.fIsCFrame[nd], ts.fIsPcall[nd], ts.fHasOpenUv[nd], ts.fNvarargs[nd], ts.fOpenUvCount[nd] =
								false, false, false, 0, 0
						elseif ctp.needsZero then
							table.clear(calleeStack)
						end
						local np = mmProto.numparams
						if np >= 1 then
							calleeStack[1] = lhs
						end
						if np >= 2 then
							calleeStack[2] = rhs
						end
						for i = 3, np do
							calleeStack[i] = nil
						end
						ts.depth, ts.activeStackSlots = nd, ts.activeStackSlots + maxstack
						if nd > ts.maxDirtyDepth then
							ts.maxDirtyDepth = nd
						end
						ts.fStackSlots[nd], ts.fMeta[nd], ts.fClosure[nd], ts.fPc[nd] = maxstack, mmMeta, mm, 1
						ts.fTop[nd], ts.fHasOpenUv[nd], ts.fIsCFrame[nd], ts.fIsPcall[nd] = np + 1, false, false, false
						ts.fVarargs[nd], ts.fNvarargs[nd], ts.fLastLine[nd], ts.fRetCont[nd] = EMPTY_VARARGS, 0, 0, nil
						if ctx.callLimit ~= nil then
							addActiveCall(ctx, ts.thread, 1)
						end
						if ctx.isGuarded and ctx.hasDebugHooks then
							ts.ic, ts.thr = getGuarded().fireOnCallHook(ctx, mmMeta, nd, 1, ts.ic, ts.thr)
						end
						ts.curStack = calleeStack
						ts.nextOp = ctp.entry
						return SWITCH
					end
				end
				-- General in-VM metamethod push (vararg or cross-context)
				local args: Stack = { lhs, rhs }
				return pushThreadedCallee(ts, depth, args, ctx, pc, retPc, retCont, a, 1, 1, 2, mm, mmMeta, false)
			end
		end
	end
	local g = getGuarded()
	local bspArg = if ctx.hasLimits then pc else 0
	local res, nic, nthr = g.execArithSlow(ts, depth, pc, op, lhs, rhs, ts.ic, bspArg, ts.thr)
	ts.ic, ts.thr = nic, nthr
	stack[a] = res
	if ctx.policyEpoch ~= compiledEpoch or meta.env ~= compiledEnv then
		return recompileAtPc(ctx, meta, retPc)
	end
	return retCont
end

-- =========================================================================
-- Opcode Closure Builders & Basic-Block Lowering
-- =========================================================================

-- Compute the word length of an instruction at `pc` in `pdata`.
local cachedCompiler: ((ModuleContext, Proto, { [any]: any }) -> CompiledProto)? = nil
local getCompiler: () -> (ModuleContext, Proto, { [any]: any }) -> CompiledProto

getCompiledProto = function(ctx: ModuleContext, proto: Proto, env: { [any]: any }): CompiledProto
	local idx = proto.id + 1
	local existing: CompiledProto? = ctx.threadedProtos[idx]
	if existing ~= nil and existing.epoch == ctx.policyEpoch and existing.env == env then
		return existing
	end
	local compiled = getCompiler()(ctx, proto, env)
	if env == ctx.env then
		ctx.threadedProtos[idx] = compiled
	end
	return compiled
end

-- =========================================================================
-- Trampoline Loop, Error Recovery, Entry Lifecycle, and vmXpcall
-- =========================================================================

local function runThreadedLoop(ts: ThreadState, entryDepth: number, resumed: boolean?): (any, any)
	local depth = ts.depth
	local meta = ts.fMeta[depth]
	local ctx = meta.ctx
	local stack = ts.fStack[depth]

	if shouldUseBytecode(ctx) then
		return getDispatch().runLoop(ts, entryDepth, resumed)
	end

	local prevEntryDepth = ts.entryDepth
	ts.entryDepth = entryDepth
	ts.curStack = stack

	if ctx.hasLimits then
		ts.ic = ctx.insnCount
		ts.thr = getGuarded().computeCheckThreshold(ctx)
	else
		ts.ic = 0
		ts.thr = math.huge
	end

	local tp: CompiledProto? = meta.tproto
	if tp == nil or tp.epoch ~= ctx.policyEpoch or tp.env ~= meta.env then
		tp = getCompiledProto(ctx, meta.proto, meta.env)
		meta.tproto = tp
	end
	local ctp = tp :: CompiledProto
	if meta.pdata == nil then
		meta.pdata = ctp.pdata
	end

	local pc = ts.fPc[depth]
	if ctx.isGuarded and ctx.hasDebugHooks and not resumed then
		ts.ic, ts.thr = getGuarded().fireOnCallHook(ctx, meta, depth, pc, ts.ic, ts.thr)
	end

	local op: Operation? = if pc == 1 then ctp.entry else ctp.opsByPc[pc]
	local switchSentinel = SWITCH

	while op do
		op = (op :: Operation)(stack, ts)
		if (op :: any) == switchSentinel then
			stack = ts.curStack
			op = ts.nextOp
		elseif op then
			op = (op :: Operation)(stack, ts)
			if (op :: any) == switchSentinel then
				stack = ts.curStack
				op = ts.nextOp
			elseif op then
				op = (op :: Operation)(stack, ts)
				if (op :: any) == switchSentinel then
					stack = ts.curStack
					op = ts.nextOp
				elseif op then
					op = (op :: Operation)(stack, ts)
					if (op :: any) == switchSentinel then
						stack = ts.curStack
						op = ts.nextOp
					end
				end
			end
		end
	end

	ts.entryDepth = prevEntryDepth
	local nret = ts.entryRetCount
	if nret <= 0 then
		return nil, nil
	elseif nret == 1 then
		return ts.entryRets[1], nil
	end
	return ts.entryRets[1], ts.entryRets[2]
end

local function captureXpcallSnapshot(ts: ThreadState, entryDepth: number)
	local existing, prevIns = ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth
	if ts.depth <= entryDepth or (existing ~= nil and entryDepth >= prevIns) then
		return
	end
	local snap: { SnapshotFrame } = {}
	for i = entryDepth + 1, if existing ~= nil and prevIns < ts.depth then prevIns else ts.depth do
		local sf = RuntimeEnv.buildSnapshotFrame(ts, i)
		if sf ~= nil then
			snap[#snap + 1] = sf :: SnapshotFrame
		end
	end
	if existing ~= nil then
		for _, sf in existing do
			snap[#snap + 1] = sf
		end
	end
	ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth = snap, entryDepth
end

local function tryRecoverInVmPcall(ts: ThreadState, entryDepth: number, err: unknown): (boolean, unknown)
	local pcallDepth = 0
	for d = ts.depth, entryDepth + 1, -1 do
		if ts.fIsPcall[d] then
			pcallDepth = d
			break
		end
	end
	if pcallDepth == 0 then
		return false, nil
	end
	local topIdx, callerDepth = findNearestLuaFrame(ts), pcallDepth - 1
	local callerCtx = if callerDepth >= 1
			and not ts.fIsCFrame[callerDepth]
			and ts.fMeta[callerDepth] ~= nil
		then ts.fMeta[callerDepth].ctx
		else nil
	local checkCtx = if topIdx >= 1 then ts.fMeta[topIdx].ctx else callerCtx
	if checkCtx ~= nil and checkCtx.hasLimits and ts.ic > checkCtx.insnCount then
		checkCtx.insnCount = ts.ic
	end
	local abortErr = if checkCtx ~= nil then getBudgetAbortErr(checkCtx) else nil
	if
		abortErr ~= nil
		and (topIdx < 1 or callerCtx == nil or callerCtx == checkCtx or getBudgetAbortErr(callerCtx) ~= nil)
	then
		return false, abortErr
	end
	local formatted = if topIdx >= 1 then formatVmError(ts, topIdx, err, false) else err
	unwindFrames(ts, pcallDepth)
	deliverPcallError(ts, pcallDepth, formatted)
	clearErrorState()
	return true, nil
end

local function unpackEntryResults(ts: ThreadState, r1: any, r2: any): ...any
	local nret = ts.entryRetCount
	if nret <= 2 then
		if nret == 0 then
			return
		elseif nret == 1 then
			return r1
		end
		return r1, r2
	end
	return table.unpack(ts.entryRets, 1, nret)
end

local function runLoopRecovering(ts: ThreadState, entryDepth: number): (boolean, any, any, unknown)
	local prevEntryDepth = ts.entryDepth
	local resumed = false
	while true do
		local ok, r1, r2 = pcall(runThreadedLoop, ts, entryDepth, resumed)
		if ok then
			ts.entryDepth = prevEntryDepth
			return true, r1, r2, nil
		end
		local recovered, overrideErr = tryRecoverInVmPcall(ts, entryDepth, r1)
		if not recovered then
			ts.entryDepth = prevEntryDepth
			return false, r1, nil, overrideErr
		end
		resumed = true
	end
end

local function throwEntryError(
	ts: ThreadState,
	entryDepth: number,
	ctx: ModuleContext,
	proto: Proto,
	err: unknown
): never
	if entryDepth >= 1 then
		error(formatVmError(ts, entryDepth, err, false), 0)
	elseif type(err) == "string" or type(err) == "number" then
		error(string.format("%s:%d: %s", ctx.shortSrc, proto.linedefined or 0, tostring(err)), 0)
	end
	error(err, 0)
end

local function pushEntryFrame(ts: ThreadState, meta: ClosureMeta, closure: (...any) -> ...any, ...: any): number
	local nargs = select("#", ...)
	return pushFrameWithArgs(ts, meta, closure, if nargs > 0 then table.pack(...) else nil, 1, nargs, true)
end

invokeClosure = function(meta: ClosureMeta, ...: any): ...any
	local ts = RuntimeEnv.getThreadState()
	local entryDepth, ctx = ts.depth, meta.ctx
	local abortErr = getBudgetAbortErr(ctx)
	if abortErr ~= nil then
		throwEntryError(ts, entryDepth, ctx, meta.proto, abortErr)
	elseif checkCallLimit(ts, ctx, entryDepth + 1, true) then
		throwEntryError(ts, entryDepth, ctx, meta.proto, stackOverflowMsg(ctx))
	end
	local isHostReentry = entryDepth > 0
	if isHostReentry and ts.hostReentryDepth >= 64 then
		error(formatVmError(ts, entryDepth, stackOverflowMsg(ctx), false), 0)
	end
	pushEntryFrame(ts, meta, meta.closure :: (...any) -> ...any, ...)
	if isHostReentry then
		ts.hostReentryDepth += 1
	end
	local ok, r1, r2, overrideErr = runLoopRecovering(ts, entryDepth)
	if isHostReentry then
		ts.hostReentryDepth -= 1
	end
	if ok then
		return unpackEntryResults(ts, r1, r2)
	end
	local topIdx = findNearestLuaFrame(ts)
	if topIdx >= 1 then
		local tCtx = ts.fMeta[topIdx].ctx
		if tCtx.hasLimits and ts.ic > tCtx.insnCount then
			tCtx.insnCount = ts.ic
		end
	end
	local formatted = if overrideErr ~= nil
		then overrideErr
		elseif topIdx >= 1 then formatVmError(ts, topIdx, r1, entryDepth > 0)
		else r1
	if ts.xpcallCaptureDepth > 0 then
		captureXpcallSnapshot(ts, entryDepth)
	end
	if entryDepth == 0 and ts.depth > 0 then
		RuntimeEnv.recordDeadSnapshot(coroutine.running(), ts)
	end
	unwindFrames(ts, entryDepth)
	error(formatted, 0)
end

local cachedCold: any = nil
local cachedColdRt: any = nil
getCold = function(): any
	if cachedCold == nil then
		cachedCold = require("./ThreadedCold")
	end
	return cachedCold
end

coldHooks = table.freeze({
	getDispatch = getDispatch,
	getGuarded = getGuarded,
	getFastcalls = getFastcalls,
	getInext = function()
		return inextFn
	end,
	recompileAtPc = recompileAtPc,
	execBinarySlowOrMm = execBinarySlowOrMm,
	instantiateClosure = instantiateClosure,
	invokeClosure = invokeClosure,
	computeModuleUpvalMutability = computeModuleUpvalMutability,
	getOpenUpval = getOpenUpval,
	wrapVal = wrapVal,
	pushCFrame = pushCFrame,
	popCFrame = popCFrame,
	pushEntryFrame = pushEntryFrame,
	runLoopRecovering = runLoopRecovering,
	captureXpcallSnapshot = captureXpcallSnapshot,
	unpackEntryResults = unpackEntryResults,
	unwindFrames = unwindFrames,
	shouldUseBytecode = shouldUseBytecode,
	checkCallLimit = checkCallLimit,
	stackOverflowMsg = stackOverflowMsg,
	EMPTY_UPVALS = EMPTY_UPVALS,
})

getCompiler = function(): (ModuleContext, Proto, { [any]: any }) -> CompiledProto
	if cachedCompiler == nil then
		local lowerMod = require("./ThreadedLower")
		cachedCompiler = lowerMod.makeCompiler(table.freeze({
			getDispatch = getDispatch,
			getGuarded = getGuarded,
			getCold = getCold,
			getLoopKernels = getLoopKernels,
			getColdHooks = function()
				return coldHooks
			end,
			getPredecoded = getPredecoded,
			computeModuleUpvalMutability = computeModuleUpvalMutability,
			getCompiledProto = getCompiledProto,
			recompileAtPc = recompileAtPc,
			closeUpvals = closeUpvals,
			clearFrameVarargs = clearFrameVarargs,
			pushThreadedCallee = pushThreadedCallee,
			execCallFallback = execCallFallback,
			execReturnGeneral = execReturnGeneral,
			execBinarySlowOrMm = execBinarySlowOrMm,
			wrapVal = wrapVal,
			EMPTY_VARARGS = EMPTY_VARARGS,
			SWITCH = SWITCH,
			MAX_ACTIVE_STACK_SLOTS = MAX_ACTIVE_STACK_SLOTS,
		}) :: any)
	end
	return cachedCompiler :: (ModuleContext, Proto, { [any]: any }) -> CompiledProto
end

local function getColdRuntime(): any
	if cachedColdRt == nil then
		cachedColdRt = getCold().makeColdRuntime(coldHooks)
	end
	return cachedColdRt
end

local function lazyVmXpcall(fn: any, errHandler: any, ...: any): (boolean, ...any)
	return getColdRuntime().vmXpcall(fn, errHandler, ...)
end

local function lazyCloneFunction(
	fn: (...any) -> ...any,
	newEnv: { [any]: any }?,
	loadOpts: LoadOptions?
): ((...any) -> ...any)?
	return getColdRuntime().cloneFunction(fn, newEnv, loadOpts)
end

local function preloadCoreSubmodules(): ()
	getCompiler()
	getCold()
	getFastcalls()
	getLoopKernels()
	getGuarded()
	getDispatch()
end

if HostEnv.isRoblox then
	preloadCoreSubmodules()
end

RuntimeEnv.registerXpcall(lazyVmXpcall)
RuntimeEnv.registerUnwindFrames(unwindFrames)

return table.freeze({
	EMPTY_UPVALS = EMPTY_UPVALS,
	SWITCH = SWITCH,
	instantiateClosure = instantiateClosure,
	cloneFunction = lazyCloneFunction,
	shouldUseBytecode = shouldUseBytecode,
	getGuarded = getGuarded,
	getDispatch = getDispatch,
	preloadCoreSubmodules = preloadCoreSubmodules,
	recompileAtPc = recompileAtPc,
})
