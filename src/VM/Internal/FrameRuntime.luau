--!strict
--!optimize 2
-- Shared frame-pool, open-upvalue, C-frame, pcall/xpcall snapshot, and error-recovery
-- helpers for Tier-2 Threaded and Tier-3 Dispatch execution.
-- Upstream Luau is MIT licensed. See ../../../LICENSE.md and ../../../UPSTREAM.json.
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../../Types")
local Verifier = require("./Verifier")

type Proto = Types.Proto
type Upval = RuntimeEnv.Upval
type PredecodedProto = RuntimeEnv.PredecodedProto
type ModuleContext = RuntimeEnv.ModuleContext
type ClosureMeta = RuntimeEnv.ClosureMeta
type ThreadState = RuntimeEnv.ThreadState
type SnapshotFrame = RuntimeEnv.SnapshotFrame
type Stack = { [number]: any }

local hostPcall = pcall
local addActiveCall = RuntimeEnv.addActiveCall
local wrapExtractedValue = RuntimeEnv.wrapExtractedValue
local markEnvNeedsHostWrappers = RuntimeEnv.markEnvNeedsHostWrappers
local bumpPolicyEpoch = RuntimeEnv.bumpPolicyEpoch
local findNearestLuaFrame = RuntimeEnv.findNearestLuaFrame
local formatVmError = RuntimeEnv.formatVmError
local clearErrorState = RuntimeEnv.clearErrorState
local getBudgetAbortErr = RuntimeEnv.getBudgetAbortErr
local EMPTY_VARARGS: { any } = table.freeze({}) :: any
local MAX_ACTIVE_STACK_SLOTS = 1_000_000

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local function stackOverflowMsg(ctx: ModuleContext): string
	return if ctx.callLimit ~= nil then "call stack overflow" else "stack overflow"
end

@native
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

@native
local function getOpenUpval(ts: ThreadState, depth: number, reg: number): Upval
	local regs = ts.fOpenUvRegs[depth]
	local objs = ts.fOpenUvObjs[depth]
	local count = ts.fOpenUvCount[depth] or 0
	local regsTbl: { number }
	local objsTbl: { Upval }
	if regs == nil or objs == nil then
		regsTbl, objsTbl = table.create(4) :: { number }, table.create(4) :: { Upval }
		ts.fOpenUvRegs[depth], ts.fOpenUvObjs[depth], ts.fOpenUvCount[depth] = regsTbl, objsTbl, 0
	else
		regsTbl, objsTbl = regs, objs
		for i = 1, count do
			if regsTbl[i] == reg then
				return objsTbl[i]
			end
		end
	end
	local uv: Upval = { ts.fStack[depth], reg, false }
	count += 1
	regsTbl[count], objsTbl[count], ts.fOpenUvCount[depth], ts.fHasOpenUv[depth] = reg, uv, count, true
	return uv
end

@native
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

@native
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

@native
local function acquireVarargsBuf(ts: ThreadState, depth: number, nvarargs: number): Stack
	local buf = ts.fVarargsBuf[depth]
	if buf == nil or (ts.fVarargsCap[depth] or 0) < nvarargs then
		local cap = if nvarargs < 8 then 8 else nvarargs
		buf = table.create(cap)
		ts.fVarargsBuf[depth], ts.fVarargsCap[depth] = buf, cap
	end
	return buf :: Stack
end

@native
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

@native
local function clearFrameVarargs(ts: ThreadState, d: number)
	local va = ts.fVarargs[d]
	if va ~= EMPTY_VARARGS then
		if va == ts.fVarargsBuf[d] then
			table.clear(va)
		end
		ts.fVarargs[d], ts.fNvarargs[d] = EMPTY_VARARGS, 0
	end
end

@native
local function pushCFrame(ts: ThreadState, fn: any, cName: string?): number
	local d = ts.depth + 1
	ts.depth = d
	ts.fIsCFrame[d], ts.fIsPcall[d], ts.fCFunc[d], ts.fCName[d] = true, false, fn, cName or false
	ts.fMeta[d], ts.fClosure[d], ts.fOpenUvCount[d], ts.fHasOpenUv[d], ts.fPc[d] = nil :: any, nil, 0, false, 0
	ts.fSavedPcallDepth[d], ts.fSavedXpcallDepth[d], ts.fSavedXpcallSnap[d], ts.fSavedXpcallIns[d] = nil, nil, nil, nil
	return d
end

-- Push an in-VM pcall C-frame with unified slot & xpcall-snapshot invariants shared across
-- both Tier-2 Threaded and Tier-3 Dispatch (`ts.pcallDepth` always stores frame index `cDepth`).
@native
local function pushPcallCFrame(
	ts: ThreadState,
	callerDepth: number,
	callA: number,
	callNRes: number,
	retPc: number
): number
	local cDepth = pushCFrame(ts, hostPcall, "pcall")
	ts.fIsPcall[cDepth], ts.fSavedPcallDepth[cDepth], ts.pcallDepth = true, ts.pcallDepth, cDepth
	ts.fCallA[cDepth], ts.fCallNRes[cDepth], ts.fRetPc[cDepth] = callA, callNRes, retPc
	ts.fCallA[callerDepth], ts.fCallNRes[callerDepth], ts.fRetPc[callerDepth] = callA, callNRes, retPc
	if ts.xpcallCaptureDepth > 0 or ts.xpcallSnapshot ~= nil then
		ts.fSavedXpcallDepth[cDepth], ts.fSavedXpcallSnap[cDepth], ts.fSavedXpcallIns[cDepth] =
			ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth
		ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth = 0, nil, 0
	end
	return cDepth
end

@native
local function popCFrame(ts: ThreadState, targetDepth: number, cDepth: number)
	local wasPcall = ts.fIsPcall[cDepth]
	local savedPcall = ts.fSavedPcallDepth[cDepth]
	local savedXp, savedSnap, savedIns =
		ts.fSavedXpcallDepth[cDepth], ts.fSavedXpcallSnap[cDepth], ts.fSavedXpcallIns[cDepth]
	ts.fIsCFrame[cDepth], ts.fIsPcall[cDepth], ts.fCFunc[cDepth], ts.fCName[cDepth], ts.fSavedPcallDepth[cDepth] =
		false, false, false, false, nil
	ts.fSavedXpcallDepth[cDepth], ts.fSavedXpcallSnap[cDepth], ts.fSavedXpcallIns[cDepth] = nil, nil, nil
	ts.depth = targetDepth
	if wasPcall or savedPcall ~= nil then
		ts.pcallDepth = savedPcall or 0
	end
	if savedXp ~= nil then
		ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth = savedXp, savedSnap, savedIns or 0
	end
end

@native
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

@native
local function unwindFrames(ts: ThreadState, targetDepth: number, co: thread?)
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

@native
local function deliverPcallError(ts: ThreadState, pcallDepth: number, formattedErr: unknown): number
	local callerDepth = pcallDepth - 1
	local callerStack, ca, cn = ts.fStack[callerDepth], ts.fCallA[pcallDepth], ts.fCallNRes[pcallDepth]
	local retPc = ts.fRetPc[pcallDepth]
	popCFrame(ts, callerDepth, pcallDepth)
	ts.fPc[callerDepth] = retPc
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

@native
local function wrapVal(ctx: ModuleContext, v: any, wr: { [unknown]: unknown }?, markTable: boolean): any
	local t = type(v)
	if t == "function" or t == "table" then
		if markTable and t == "table" and not ctx.needsHostWrappers then
			ctx.needsHostWrappers = true
			bumpPolicyEpoch(ctx)
			markEnvNeedsHostWrappers(ctx.env)
		end
		return wrapExtractedValue(v, wr)
	elseif markTable and t == "userdata" and not ctx.needsHostWrappers then
		ctx.needsHostWrappers = true
		bumpPolicyEpoch(ctx)
		markEnvNeedsHostWrappers(ctx.env)
	end
	return v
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
		if ts.fIsCFrame[d] and ts.fIsPcall[d] then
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

@native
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

-- Check whether any active stack slot check exceeds MAX_ACTIVE_STACK_SLOTS.
local function checkStackSlots(ts: ThreadState, frameSlots: number, nvarargs: number)
	if ts.activeStackSlots + frameSlots > MAX_ACTIVE_STACK_SLOTS then
		error(if nvarargs > 0 or frameSlots > 255 then "too many results to unpack" else "call stack overflow", 0)
	end
end

return table.freeze({
	EMPTY_VARARGS = EMPTY_VARARGS,
	MAX_ACTIVE_STACK_SLOTS = MAX_ACTIVE_STACK_SLOTS,
	stackOverflowMsg = stackOverflowMsg,
	checkCallLimit = checkCallLimit,
	getPredecoded = getPredecoded,
	getOpenUpval = getOpenUpval,
	closeUpvals = closeUpvals,
	acquireDepthStack = acquireDepthStack,
	acquireVarargsBuf = acquireVarargsBuf,
	clearDirtyStacks = clearDirtyStacks,
	clearFrameVarargs = clearFrameVarargs,
	pushCFrame = pushCFrame,
	pushPcallCFrame = pushPcallCFrame,
	popCFrame = popCFrame,
	releaseTopFrame = releaseTopFrame,
	unwindFrames = unwindFrames,
	deliverPcallError = deliverPcallError,
	wrapVal = wrapVal,
	captureXpcallSnapshot = captureXpcallSnapshot,
	tryRecoverInVmPcall = tryRecoverInVmPcall,
	unpackEntryResults = unpackEntryResults,
	checkStackSlots = checkStackSlots,
})
