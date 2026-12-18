--!strict
--!native
--!optimize 2
-- Lazy-loaded cold opcode builders, vmXpcall, and cloneFunction for the block-threaded VM.
-- Split out of Threaded.luau so cold_require stays lean while preserving identical runtime closures.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeDefs = require("../../Internal/BytecodeDefs")
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../../Types")
local Verifier = require("./Verifier")

type Proto = Types.Proto
type LoadOptions = Types.LoadOptions
type Upval = RuntimeEnv.Upval
type PredecodedProto = RuntimeEnv.PredecodedProto
type ModuleContext = RuntimeEnv.ModuleContext
type ClosureMeta = RuntimeEnv.ClosureMeta
type ThreadState = RuntimeEnv.ThreadState
type Stack = { [number]: any }
type Operation = (stack: Stack, ts: ThreadState) -> any

export type ColdHooks = {
	getDispatch: () -> any,
	getGuarded: () -> any,
	getFastcalls: () -> any,
	getInext: () -> any,
	recompileAtPc: (ctx: ModuleContext, meta: ClosureMeta, pc: number) -> Operation,
	execBinarySlowOrMm: (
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
	) -> Operation?,
	instantiateClosure: (
		ctx: ModuleContext,
		proto: Proto,
		upvals: { any },
		env: { [any]: any },
		upvalMutable: { boolean }?
	) -> (...any) -> ...any,
	invokeClosure: (meta: ClosureMeta, ...any) -> ...any,
	computeModuleUpvalMutability: (ctx: ModuleContext) -> { [number]: { boolean } },
	getOpenUpval: (ts: ThreadState, depth: number, reg: number) -> Upval,
	wrapVal: (ctx: ModuleContext, v: any, wr: { [unknown]: unknown }?, markTable: boolean) -> any,
	pushCFrame: (ts: ThreadState, fn: any, cName: string?) -> number,
	popCFrame: (
		ts: ThreadState,
		targetDepth: number,
		cDepth: number,
		savedPcall: number?,
		savedXp: number?,
		savedSnap: any?,
		savedIns: number?
	) -> (),
	pushEntryFrame: (ts: ThreadState, meta: ClosureMeta, closure: (...any) -> ...any, ...any) -> number,
	runLoopRecovering: (ts: ThreadState, entryDepth: number) -> (boolean, any, any, unknown),
	captureXpcallSnapshot: (ts: ThreadState, entryDepth: number) -> (),
	unpackEntryResults: (ts: ThreadState, r1: any, r2: any) -> ...any,
	unwindFrames: (ts: ThreadState, targetDepth: number, co: thread?) -> (),
	shouldUseBytecode: (ctx: ModuleContext) -> boolean,
	checkCallLimit: (ts: ThreadState, ctx: ModuleContext, newDepth: number, allowHeadroom: boolean?) -> boolean,
	stackOverflowMsg: (ctx: ModuleContext) -> string,
	EMPTY_UPVALS: { any },
}

local VOP = RuntimeEnv.VOP
local VOP_AFFINE_K, VOP_MINUS, VOP_NOT = VOP.AFFINE_K, VOP.MINUS, VOP.NOT
local VOP_AND, VOP_OR, VOP_ANDK, VOP_ORK, VOP_LENGTH, VOP_CONCAT =
	VOP.AND, VOP.OR, VOP.ANDK, VOP.ORK, VOP.LENGTH, VOP.CONCAT
local VOP_GETGLOBAL, VOP_SETGLOBAL, VOP_NAMECALL = VOP.GETGLOBAL, VOP.SETGLOBAL, VOP.NAMECALL
local VOP_DUPTABLE, VOP_NEWTABLE, VOP_SETLIST = VOP.DUPTABLE, VOP.NEWTABLE, VOP.SETLIST
local VOP_FORGPREP_INEXT, VOP_FORGPREP_NEXT, VOP_FORGLOOP = VOP.FORGPREP_INEXT, VOP.FORGPREP_NEXT, VOP.FORGLOOP
local VOP_FASTCALL1, VOP_FASTCALL2, VOP_FASTCALL2K, VOP_FASTCALL3, VOP_FASTCALL =
	VOP.FASTCALL1, VOP.FASTCALL2, VOP.FASTCALL2K, VOP.FASTCALL3, VOP.FASTCALL
local VOP_NEWCLOSURE, VOP_DUPCLOSURE, VOP_GETVARARGS = VOP.NEWCLOSURE, VOP.DUPCLOSURE, VOP.GETVARARGS

local Builtins = BytecodeDefs.Builtins
local LBF_TYPE, LBF_STRING_BYTE, LBF_STRING_LEN, LBF_STRING_SUB =
	Builtins.LBF_TYPE, Builtins.LBF_STRING_BYTE, Builtins.LBF_STRING_LEN, Builtins.LBF_STRING_SUB
local LBF_SELECT_VARARG, LBF_SETMETATABLE, LBF_TOSTRING, LBF_TABLE_CREATE =
	Builtins.LBF_SELECT_VARARG, Builtins.LBF_SETMETATABLE, Builtins.LBF_TOSTRING, Builtins.LBF_TABLE_CREATE
local LCT_VAL, LCT_REF = BytecodeDefs.Captures.LCT_VAL, BytecodeDefs.Captures.LCT_REF

local hostInext: any = (ipairs :: any)({})
local typeofFn: (any) -> string = (typeof or type) :: any
local closureMeta, findNearestLuaFrame = RuntimeEnv.closureMeta, RuntimeEnv.findNearestLuaFrame
local wrapExtractedValue, chargeMemory, getBudgetAbortErr =
	RuntimeEnv.wrapExtractedValue, RuntimeEnv.chargeMemory, RuntimeEnv.getBudgetAbortErr
local hostError, hostXpcall, hostNext = RuntimeEnv.hostError, RuntimeEnv.hostXpcall, RuntimeEnv.hostNext
local envContexts = RuntimeEnv.envContexts
local resolveLiveMetatable, roProxyData, HOST_WRAPPERS =
	RuntimeEnv.resolveLiveMetatable, RuntimeEnv.roProxyData, RuntimeEnv.HOST_WRAPPERS
local resolveShadowedInstanceMethod = RuntimeEnv.resolveShadowedInstanceMethod
local invalidateEnvAll, formatVmError = RuntimeEnv.invalidateEnvAll, RuntimeEnv.formatVmError
local clearErrorState, recordLockedMetatable, cloneDuptableSeed =
	RuntimeEnv.clearErrorState, RuntimeEnv.recordLockedMetatable, Verifier.cloneDuptableSeed

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local function lowerColdVop(
	hooks: ColdHooks,
	ctx: ModuleContext,
	_proto: Proto,
	pdata: PredecodedProto,
	env: { [any]: any },
	_upvalMutable: { boolean },
	opsByPc: { [number]: Operation },
	pc: number,
	nextPc: number,
	compiledEpoch: number,
	blockCost: number,
	cont: Operation,
	bindTarget: (number, (Operation) -> ()) -> (),
	bindExact: (number, (Operation) -> ()) -> ()
): Operation
	local ops, argA, argB, argC, argD, auxVal = pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
	local op, a = ops[pc], argA[pc]
	local isGuarded, hasLimits = ctx.isGuarded, ctx.hasLimits
	local hasWriteLimits = ctx.hasWriteLimits
	local needsWrap = ctx.needsHostWrappers
	local wr = ctx.resourceLimitWrappers
	local protos = ctx.protos
	local bspArg = if hasLimits then pc else 0
	local extraCost = if hasLimits and blockCost > 1 then blockCost - 1 else 0
	local getDispatch = hooks.getDispatch
	local getGuarded = hooks.getGuarded
	local getFastcalls = hooks.getFastcalls
	local recompileAtPc = hooks.recompileAtPc
	local instantiateClosure = hooks.instantiateClosure
	local invokeClosure = hooks.invokeClosure
	local computeModuleUpvalMutability = hooks.computeModuleUpvalMutability
	local getOpenUpval = hooks.getOpenUpval
	local EMPTY_UPVALS = hooks.EMPTY_UPVALS

	if op == VOP_AFFINE_K then
		local b, c, k1, k2 = argB[pc], argC[pc], auxVal[pc], argD[pc]
		local tmp = bit32.rshift(c, 1)
		local isSub = bit32.band(c, 1) ~= 0
		local slowNext: Operation = nil :: any
		bindExact(pc + 1, function(f: Operation)
			slowNext = f
		end)
		if isSub then
			return function(stack: Stack, ts: ThreadState): any
				local lhs = stack[b]
				if type(lhs) == "number" then
					local prod = lhs * k1
					stack[tmp], stack[a] = prod, prod - k2
					return cont
				end
				local d = ts.depth
				local g = getGuarded()
				local res, nic, nthr = g.execArithSlow(ts, d, pc, op, lhs, k1, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[tmp] = res
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, pc + 1)
				end
				return slowNext
			end
		end
		return function(stack: Stack, ts: ThreadState): any
			local lhs = stack[b]
			if type(lhs) == "number" then
				local prod = lhs * k1
				stack[tmp], stack[a] = prod, prod + k2
				return cont
			end
			local d = ts.depth
			local g = getGuarded()
			local res, nic, nthr = g.execArithSlow(ts, d, pc, op, lhs, k1, ts.ic + extraCost, bspArg, ts.thr)
			ts.ic, ts.thr = nic, nthr
			stack[tmp] = res
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, pc + 1)
			end
			return slowNext
		end
	elseif op == VOP_MINUS then
		local b = argB[pc]
		return function(stack: Stack, ts: ThreadState): any
			local v = stack[b]
			if type(v) == "number" then
				stack[a] = -v
				return cont
			end
			local d = ts.depth
			local g = getGuarded()
			local res, nic, nthr = g.execArithSlow(ts, d, pc, op, v, nil, ts.ic + extraCost, bspArg, ts.thr)
			ts.ic, ts.thr = nic, nthr
			stack[a] = res
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, nextPc)
			end
			return cont
		end
	elseif op == VOP_NOT then
		local b = argB[pc]
		return function(stack: Stack): any
			stack[a] = not stack[b]
			return cont
		end
	elseif op == VOP_AND or op == VOP_OR then
		local b, c = argB[pc], argC[pc]
		if op == VOP_AND then
			return function(stack: Stack): any
				local v = stack[b]
				stack[a] = if v then stack[c] else v
				return cont
			end
		end
		return function(stack: Stack): any
			local v = stack[b]
			stack[a] = if v then v else stack[c]
			return cont
		end
	elseif op == VOP_ANDK or op == VOP_ORK then
		local b, k = argB[pc], auxVal[pc]
		if op == VOP_ANDK then
			return function(stack: Stack): any
				local v = stack[b]
				stack[a] = if v then k else v
				return cont
			end
		end
		return function(stack: Stack): any
			local v = stack[b]
			stack[a] = if v then v else k
			return cont
		end
	elseif op == VOP_LENGTH then
		local b = argB[pc]
		return function(stack: Stack, ts: ThreadState): any
			local v = stack[b]
			local tv = type(v)
			if tv == "string" or (tv == "table" and getmetatable(v :: any) == nil) then
				stack[a] = #v
				return cont
			end
			local d = ts.depth
			local g = getGuarded()
			if isGuarded then
				ts.ic, ts.thr = g.flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
			else
				ts.fPc[d] = pc
			end
			local np = getDispatch().stepColdOpcode(ts, d, pc, op, a)
			if hasLimits then
				ts.ic = ctx.insnCount
				ts.thr = g.computeCheckThreshold(ctx)
			end
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, np)
			end
			return cont
		end
	elseif op == VOP_CONCAT then
		local b, c = argB[pc], argC[pc]
		local maxStr, maxMem = ctx.maxStringLength, ctx.maxMemoryBytes
		if c <= b + 2 and maxStr == nil and maxMem == nil then
			if c == b + 1 then
				return function(stack: Stack, ts: ThreadState): any
					local s1, s2 = stack[b], stack[c]
					local t1, t2 = type(s1), type(s2)
					if (t1 == "string" or t1 == "number") and (t2 == "string" or t2 == "number") then
						stack[a] = s1 .. s2
						return cont
					end
					local d = ts.depth
					local g = getGuarded()
					if isGuarded then
						ts.ic, ts.thr = g.flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
					else
						ts.fPc[d] = pc
					end
					local res = s1 .. s2
					if hasLimits and (ctx.insnCount ~= ts.ic or ctx.interrupted or ctx.budgetAbortErr ~= nil) then
						ts.ic, ts.thr = g.syncAfterExternal(ctx, ts, d, pc, ts.thr)
					end
					stack[a] = res
					local meta = ts.fMeta[d]
					if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
						return recompileAtPc(ctx, meta, nextPc)
					end
					return cont
				end
			else -- c == b + 2 (3-way concat!)
				local b1 = b + 1
				return function(stack: Stack, ts: ThreadState): any
					local s1, s2, s3 = stack[b], stack[b1], stack[c]
					local t1, t2, t3 = type(s1), type(s2), type(s3)
					if
						(t1 == "string" or t1 == "number")
						and (t2 == "string" or t2 == "number")
						and (t3 == "string" or t3 == "number")
					then
						stack[a] = s1 .. s2 .. s3
						return cont
					end
					local d = ts.depth
					local g = getGuarded()
					if isGuarded then
						ts.ic, ts.thr = g.flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
					else
						ts.fPc[d] = pc
					end
					local res = s1 .. s2 .. s3
					if hasLimits and (ctx.insnCount ~= ts.ic or ctx.interrupted or ctx.budgetAbortErr ~= nil) then
						ts.ic, ts.thr = g.syncAfterExternal(ctx, ts, d, pc, ts.thr)
					end
					stack[a] = res
					local meta = ts.fMeta[d]
					if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
						return recompileAtPc(ctx, meta, nextPc)
					end
					return cont
				end
			end
		end
		return function(stack: Stack, ts: ThreadState): any
			local d = ts.depth
			local g = getGuarded()
			if isGuarded then
				ts.ic, ts.thr = g.flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
			else
				ts.fPc[d] = pc
			end
			getDispatch().execConcat(stack, a, b, c, ctx.maxStringLength, ctx)
			if hasLimits and (ctx.insnCount ~= ts.ic or ctx.interrupted or ctx.budgetAbortErr ~= nil) then
				ts.ic, ts.thr = g.syncAfterExternal(ctx, ts, d, pc, ts.thr)
			end
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, nextPc)
			end
			return cont
		end
	elseif op == VOP_GETGLOBAL then
		local key, invFlag = auxVal[pc], argC[pc]
		if invFlag == 0 and ctx.getGlobal == nil then
			return function(stack: Stack, ts: ThreadState): any
				local v = rawget(env, key)
				if v ~= nil then
					if needsWrap and (type(v) == "function" or type(v) == "table") then
						v = wrapExtractedValue(v, wr)
					end
					stack[a] = v
					return cont
				elseif getmetatable(env :: any) == nil then
					stack[a] = nil
					return cont
				end
				local d = ts.depth
				local g = getGuarded()
				ts.ic, ts.thr = g.flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
				local gv = env[key]
				if hasLimits and (ctx.insnCount ~= ts.ic or ctx.interrupted or ctx.budgetAbortErr ~= nil) then
					ts.ic, ts.thr = g.syncAfterExternal(ctx, ts, d, pc, ts.thr)
				end
				stack[a] = wrapExtractedValue(gv, wr)
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		end
		return function(stack: Stack, ts: ThreadState): any
			local d = ts.depth
			local g = getGuarded()
			ts.ic, ts.thr = g.flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
			if invFlag ~= 0 then
				invalidateEnvAll(ctx, env)
			end
			local v = if ctx.getGlobal ~= nil then ctx.getGlobal(key, env) else env[key]
			if hasLimits and (ctx.insnCount ~= ts.ic or ctx.interrupted or ctx.budgetAbortErr ~= nil) then
				ts.ic, ts.thr = g.syncAfterExternal(ctx, ts, d, pc, ts.thr)
			end
			stack[a] = wrapExtractedValue(v, wr)
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, nextPc)
			end
			return cont
		end
	elseif op == VOP_SETGLOBAL then
		local key, invFlag = auxVal[pc], argC[pc]
		if invFlag == 0 and ctx.setGlobal == nil and not hasWriteLimits then
			return function(stack: Stack, ts: ThreadState): any
				local val = stack[a]
				if
					(
						type(val) == "number"
						or (type(val) ~= "function" and type(val) ~= "table" and type(val) ~= "userdata")
					)
					and not table.isfrozen(env)
					and (rawget(env, key) ~= nil or getmetatable(env :: any) == nil)
				then
					env[key] = val
					return cont
				end
				local d = ts.depth
				local g = getGuarded()
				ts.ic, ts.thr = g.execSetTableSlow(ts, d, pc, env, key, val, invFlag, ts.ic + extraCost, bspArg, ts.thr)
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		end
		return function(stack: Stack, ts: ThreadState): any
			local d = ts.depth
			local g = getGuarded()
			ts.ic, ts.thr =
				g.execSetTableSlow(ts, d, pc, env, key, stack[a], invFlag, ts.ic + extraCost, bspArg, ts.thr)
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, nextPc)
			end
			return cont
		end
	elseif op == VOP_NAMECALL then
		local b, methodName = argB[pc], auxVal[pc]
		local a1 = a + 1
		local blockStr = ctx.blockStringMethods
		return function(stack: Stack, ts: ThreadState): any
			local obj = stack[b]
			stack[a1] = obj
			local resolved: any = nil
			local ot = type(obj)
			if ot == "table" and obj ~= env then
				resolved = rawget(obj, methodName)
				if resolved == nil then
					local mt = resolveLiveMetatable(obj)
					local idx = if mt ~= nil then rawget(mt, "__index") else nil
					resolved = if type(idx) == "table" then rawget(idx :: { [any]: unknown }, methodName) else nil
				end
			elseif ot == "string" and not blockStr then
				resolved = (string :: any)[methodName]
			end
			if resolved ~= nil then
				if closureMeta[resolved] ~= nil then
					stack[a] = resolved
					return cont
				end
				if
					(needsWrap or HOST_WRAPPERS[resolved] ~= nil)
					and (type(resolved) == "function" or type(resolved) == "table")
				then
					resolved = wrapExtractedValue(resolved, wr)
				elseif type(resolved) == "userdata" and typeofFn(resolved) == "Instance" then
					resolved = resolveShadowedInstanceMethod(obj, methodName, resolved)
				end
				stack[a] = resolved
				return cont
			end
			local d = ts.depth
			local g = getGuarded()
			local v, nic, nthr =
				g.execGuardedLookup(ts, d, pc, true, obj, methodName, ts.ic + extraCost, bspArg, ts.thr)
			ts.ic, ts.thr = nic, nthr
			stack[a] = v
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, nextPc)
			end
			return cont
		end
	elseif op == VOP_DUPTABLE then
		local tmpl = auxVal[pc]
		if not hasWriteLimits then
			return function(stack: Stack): any
				stack[a] = table.clone(tmpl)
				return cont
			end
		end
		local tc = pdata.kValues[argD[pc]]
		local kLen = if type(tc) == "table" then (tc :: { length: number }).length else 0
		local memCost = kLen * 32 + 64
		return function(stack: Stack, ts: ThreadState): any
			local d = ts.depth
			if ctx.maxTableSize ~= nil and kLen > ctx.maxTableSize then
				ts.fPc[d] = pc
				error("table size limit exceeded", 0)
			end
			if ctx.maxMemoryBytes ~= nil then
				ts.fPc[d] = pc
				chargeMemory(ctx, memCost)
			end
			stack[a] = table.clone(tmpl)
			return cont
		end
	elseif op == VOP_NEWTABLE then
		local arrCap, bRaw = argD[pc], argB[pc] - 1
		local hashSize = if bRaw > 0 then bit32.lshift(1, bRaw - 1) else 0
		if not hasWriteLimits then
			if arrCap > 0 then
				return function(stack: Stack): any
					stack[a] = table.create(arrCap)
					return cont
				end
			elseif bRaw > 0 then
				return function(stack: Stack): any
					stack[a] = cloneDuptableSeed(hashSize)
					return cont
				end
			end
			return function(stack: Stack): any
				stack[a] = {}
				return cont
			end
		end
		local rawAux = pdata.code[pc + 1] or 0
		return function(stack: Stack, ts: ThreadState): any
			local d = ts.depth
			if ctx.maxTableSize ~= nil then
				if rawAux > ctx.maxTableSize or hashSize > ctx.maxTableSize or rawAux + hashSize > ctx.maxTableSize then
					ts.fPc[d] = pc
					error("table size limit exceeded", 0)
				end
			end
			if ctx.maxMemoryBytes ~= nil then
				ts.fPc[d] = pc
				chargeMemory(ctx, (arrCap + hashSize) * 16 + 64)
			end
			stack[a] = if arrCap > 0 then table.create(arrCap) elseif bRaw > 0 then cloneDuptableSeed(hashSize) else {}
			return cont
		end
	elseif op == VOP_SETLIST then
		local b, c, startIdx = argB[pc], argC[pc], argD[pc]
		if c > 1 and not hasWriteLimits then
			local count = c - 1
			return function(stack: Stack, ts: ThreadState): any
				local tbl = stack[a]
				if
					type(tbl) == "table"
					and getmetatable(tbl :: any) == nil
					and tbl ~= env
					and not table.isfrozen(tbl)
				then
					for i = 0, count - 1 do
						tbl[startIdx + i] = stack[b + i]
					end
					return cont
				end
				local d = ts.depth
				if isGuarded then
					ts.ic, ts.thr = getGuarded().flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
				else
					ts.fPc[d] = pc
				end
				getDispatch().stepColdOpcode(ts, d, pc, op, a)
				if hasLimits then
					ts.ic = ctx.insnCount
					ts.thr = getGuarded().computeCheckThreshold(ctx)
				end
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		end
		return function(_stack: Stack, ts: ThreadState): any
			local d = ts.depth
			if isGuarded then
				ts.ic, ts.thr = getGuarded().flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
			else
				ts.fPc[d] = pc
			end
			getDispatch().stepColdOpcode(ts, d, pc, op, a)
			if hasLimits then
				ts.ic = ctx.insnCount
				ts.thr = getGuarded().computeCheckThreshold(ctx)
			end
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, nextPc)
			end
			return cont
		end
	elseif op == VOP_FORGPREP_INEXT or op == VOP_FORGPREP_NEXT then
		local target = argD[pc]
		local loopCont: Operation = nil :: any
		bindTarget(target, function(f: Operation)
			loopCont = f
		end)
		local isBackward = target <= pc
		return function(stack: Stack, ts: ThreadState): any
			if type(stack[a]) == "function" then
				if hasLimits and isBackward then
					local ic = ts.ic + blockCost
					if ic >= ts.thr then
						ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, true)
					else
						ts.ic = ic
					end
				end
				return loopCont
			end
			local d = ts.depth
			if isGuarded then
				ts.ic, ts.thr = getGuarded().flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
			else
				ts.fPc[d] = pc
			end
			getDispatch().execForGPrep(ts, d, op, a, target)
			if hasLimits then
				ts.ic = ctx.insnCount
				ts.thr = getGuarded().computeCheckThreshold(ctx)
				if isBackward and (ctx.interrupted or ctx.budgetAbortErr ~= nil or ts.ic >= ts.thr) then
					ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, d, pc, ts.ic, true)
				end
			end
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, target)
			end
			return loopCont
		end
	elseif op == VOP_FORGLOOP then
		local nvars, target = argC[pc], argD[pc]
		local loopCont: Operation = nil :: any
		bindTarget(target, function(f: Operation)
			loopCont = f
		end)
		local a1, a2, a3, a4 = a + 1, a + 2, a + 3, a + 4
		return function(stack: Stack, ts: ThreadState): any
			local fn, tbl = stack[a], stack[a1]
			local inextFn = hooks.getInext()
			local curKey = stack[a2]
			if
				(fn == hostInext or (inextFn ~= nil and fn == inextFn))
				and type(tbl) == "table"
				and tbl ~= env
				and type(curKey) == "number"
			then
				local idx = curKey + 1
				local v = rawget(tbl, idx)
				if v ~= nil then
					if needsWrap and (type(v) == "function" or type(v) == "table") then
						v = wrapExtractedValue(v, wr)
					end
					stack[a2], stack[a3] = idx, idx
					if nvars >= 2 then
						stack[a4] = v
					end
					for i = 3, nvars do
						stack[a2 + i] = nil
					end
					if hasLimits then
						local ic = ts.ic + blockCost
						if ic >= ts.thr then
							ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, true)
						else
							ts.ic = ic
						end
					end
					return loopCont
				end
				return cont
			elseif
				(fn == hostNext or fn == RuntimeEnv.vmNext)
				and type(tbl) == "table"
				and tbl ~= env
				and roProxyData[tbl] == nil
			then
				ts.fPc[ts.depth] = pc
				local k, v = hostNext(tbl, curKey)
				if k ~= nil then
					if needsWrap then
						if type(k) == "function" or type(k) == "table" then
							k = wrapExtractedValue(k, wr)
						end
						if type(v) == "function" or type(v) == "table" then
							v = wrapExtractedValue(v, wr)
						end
					end
					stack[a2], stack[a3] = k, k
					if nvars >= 2 then
						stack[a4] = v
					end
					for i = 3, nvars do
						stack[a2 + i] = nil
					end
					if hasLimits then
						local ic = ts.ic + blockCost
						if ic >= ts.thr then
							ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, true)
						else
							ts.ic = ic
						end
					end
					return loopCont
				end
				return cont
			end
			local d = ts.depth
			if isGuarded then
				ts.ic, ts.thr = getGuarded().flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
			else
				ts.fPc[d] = pc
			end
			local nextLoopPc = getDispatch().execForGLoopSlow(ts, d, pc, a, nvars, target)
			local okLoop = nextLoopPc == target
			if hasLimits then
				ts.ic = ctx.insnCount
				ts.thr = getGuarded().computeCheckThreshold(ctx)
				if okLoop and ts.ic >= ts.thr then
					ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, d, pc, ts.ic, true)
				end
			end
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, nextLoopPc)
			end
			return if okLoop then loopCont else cont
		end
	elseif op >= VOP_FASTCALL1 and op <= VOP_FASTCALL then
		local fcInfo = pdata.fcInfo
		local fc = if fcInfo ~= nil then fcInfo[pc] else nil
		if ctx.safeenv and fc ~= nil and (fc.rootBit == 0 or bit32.btest(ctx.safeRootsMask, fc.rootBit)) then
			local bfid, ra, callB, callNresults, afterCallPc = fc.bfid, fc.ra, fc.callB, fc.callNresults, fc.afterCallPc
			local afterCont: Operation = nil :: any
			bindTarget(afterCallPc, function(f: Operation)
				afterCont = f
			end)
			if
				op == VOP_FASTCALL2
				and bfid == LBF_SETMETATABLE
				and callB == 3
				and (callNresults == 1 or callNresults == -1)
			then
				local b, c = argB[pc], argC[pc]
				local openTop = callNresults == -1
				return function(stack: Stack, ts: ThreadState): any
					local v1, v2 = stack[b], stack[c]
					if
						type(v1) == "table"
						and (v2 == nil or type(v2) == "table")
						and v1 ~= env
						and v1 ~= ctx.env
						and envContexts[v1] == nil
						and not table.isfrozen(v1)
						and getmetatable(v1 :: any) == nil
					then
						local r = setmetatable(v1 :: any, v2 :: any)
						if v2 ~= nil then
							recordLockedMetatable(v1, v2)
						end
						stack[ra] = r
						if openTop then
							ts.fTop[ts.depth] = ra + 1
						end
						return afterCont
					end
					return cont
				end
			end
			-- Direct baked single-result fastcall closures!
			if callNresults == 1 then
				if op == VOP_FASTCALL1 and bfid == LBF_SELECT_VARARG and callB == 0 then
					local b = argB[pc]
					return function(stack: Stack, ts: ThreadState): any
						local arg = stack[b]
						local d = ts.depth
						if arg == "#" then
							stack[ra] = ts.fNvarargs[d]
							return afterCont
						elseif type(arg) == "number" then
							local nva = ts.fNvarargs[d]
							local n = if arg < 0 then math.ceil(arg) else math.floor(arg)
							if n ~= 0 then
								local idx = if n < 0 then (nva + n + 1) else n
								if idx >= 1 then
									stack[ra] = if idx <= nva then ts.fVarargs[d][idx] else nil
									return afterCont
								end
							end
						end
						return cont
					end
				elseif op == VOP_FASTCALL1 and callB == 2 then
					local b = argB[pc]
					local ufn: ((number) -> number)? = getFastcalls().PURE_UNARY_NUM_FNS[bfid]
					if ufn ~= nil then
						return function(stack: Stack): any
							local v1 = stack[b]
							if type(v1) == "number" then
								stack[ra] = ufn(v1)
								return afterCont
							end
							return cont
						end
					elseif bfid == LBF_TYPE then
						return function(stack: Stack): any
							stack[ra] = type(stack[b])
							return afterCont
						end
					elseif bfid == LBF_STRING_LEN then
						return function(stack: Stack): any
							local v1 = stack[b]
							if type(v1) == "string" then
								stack[ra] = #v1
								return afterCont
							end
							return cont
						end
					elseif bfid == LBF_STRING_BYTE then
						return function(stack: Stack): any
							local v1 = stack[b]
							if type(v1) == "string" then
								local r = string.byte(v1)
								if r ~= nil then
									stack[ra] = r
									return afterCont
								end
							end
							return cont
						end
					elseif bfid == LBF_TOSTRING and ctx.maxStringLength == nil and ctx.maxMemoryBytes == nil then
						return function(stack: Stack, ts: ThreadState): any
							local v1 = stack[b]
							local tv = type(v1)
							if tv == "number" or tv == "string" or tv == "boolean" then
								stack[ra] = tostring(v1)
								return afterCont
							end
							local d = ts.depth
							if isGuarded then
								ts.ic, ts.thr =
									getGuarded().flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
							else
								ts.fPc[d] = pc
							end
							local res = tostring(v1)
							if
								hasLimits and (ctx.insnCount ~= ts.ic or ctx.interrupted or ctx.budgetAbortErr ~= nil)
							then
								ts.ic, ts.thr = getGuarded().syncAfterExternal(ctx, ts, d, pc, ts.thr)
							end
							stack[ra] = res
							local meta = ts.fMeta[d]
							if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
								return recompileAtPc(ctx, meta, afterCallPc)
							end
							return afterCont
						end
					elseif bfid == LBF_TABLE_CREATE and ctx.maxMemoryBytes == nil then
						local maxTbl = ctx.maxTableSize
						return function(stack: Stack): any
							local v1 = stack[b]
							if type(v1) == "number" and v1 == v1 and v1 > -1 and v1 <= 65536 then
								local sz = if v1 >= 0 then math.floor(v1) else 0
								if maxTbl == nil or sz <= maxTbl then
									stack[ra] = table.create(sz)
									return afterCont
								end
							end
							return cont
						end
					end
				elseif (op == VOP_FASTCALL2 or op == VOP_FASTCALL2K) and callB == 3 then
					local isK = op == VOP_FASTCALL2K
					local b, cOrK = argB[pc], if isK then auxVal[pc] else argC[pc]
					local bfn: ((number, number) -> number)? = getFastcalls().PURE_BINARY_NUM_FNS[bfid]
					if bfn ~= nil then
						if isK then
							return function(stack: Stack): any
								local v1 = stack[b]
								if type(v1) == "number" and type(cOrK) == "number" then
									stack[ra] = bfn(v1, cOrK)
									return afterCont
								end
								return cont
							end
						end
						return function(stack: Stack): any
							local v1, v2 = stack[b], stack[cOrK]
							if type(v1) == "number" and type(v2) == "number" then
								stack[ra] = bfn(v1, v2)
								return afterCont
							end
							return cont
						end
					elseif bfid == LBF_STRING_BYTE then
						if isK then
							return function(stack: Stack): any
								local v1 = stack[b]
								if type(v1) == "string" and type(cOrK) == "number" then
									local r = string.byte(v1, cOrK)
									if r ~= nil then
										stack[ra] = r
										return afterCont
									end
								end
								return cont
							end
						end
						return function(stack: Stack): any
							local v1, v2 = stack[b], stack[cOrK]
							if type(v1) == "string" and type(v2) == "number" then
								local r = string.byte(v1, v2)
								if r ~= nil then
									stack[ra] = r
									return afterCont
								end
							end
							return cont
						end
					elseif bfid == LBF_STRING_SUB and ctx.maxMemoryBytes == nil then
						if isK then
							return function(stack: Stack): any
								local v1 = stack[b]
								if type(v1) == "string" and type(cOrK) == "number" then
									stack[ra] = string.sub(v1, cOrK)
									return afterCont
								end
								return cont
							end
						end
						return function(stack: Stack): any
							local v1, v2 = stack[b], stack[cOrK]
							if type(v1) == "string" and type(v2) == "number" then
								stack[ra] = string.sub(v1, v2)
								return afterCont
							end
							return cont
						end
					end
				elseif op == VOP_FASTCALL3 and callB == 4 and bfid == LBF_STRING_SUB and ctx.maxMemoryBytes == nil then
					local b, c, dReg = argB[pc], argC[pc], argB[pc + 1]
					return function(stack: Stack): any
						local v1, v2, v3 = stack[b], stack[c], stack[dReg]
						if type(v1) == "string" and type(v2) == "number" and type(v3) == "number" then
							stack[ra] = string.sub(v1, v2, v3)
							return afterCont
						end
						return cont
					end
				end
			end
			-- Generic Fastcalls.execFastcallOp handler
			if fc.handler ~= nil then
				return function(_stack: Stack, ts: ThreadState): any
					local d = ts.depth
					if isGuarded then
						ts.ic, ts.thr = getGuarded().flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
					else
						ts.fPc[d] = pc
					end
					local np = getFastcalls().execFastcallOp(ts, pc, op)
					if hasLimits and (ctx.insnCount ~= ts.ic or ctx.interrupted or ctx.budgetAbortErr ~= nil) then
						ts.ic, ts.thr = getGuarded().syncAfterExternal(ctx, ts, d, np, ts.thr)
					end
					local meta = ts.fMeta[d]
					if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
						return recompileAtPc(ctx, meta, np)
					end
					if np == afterCallPc then
						return afterCont
					end
					return cont
				end
			end
		end
		return cont
	elseif op == VOP_NEWCLOSURE or op == VOP_DUPCLOSURE then
		local isDup = op == VOP_DUPCLOSURE
		local childFid = argD[pc]
		local childProto = protos[childFid + 1]
		local nups = childProto.nups
		local mutMap = computeModuleUpvalMutability(ctx)
		local childMut = mutMap[childProto.id + 1]
		local capTypes: { number } = table.create(nups, 0)
		local capRegs: { number } = table.create(nups, 0)
		for ui = 1, nups do
			capTypes[ui] = argA[pc + ui]
			capRegs[ui] = argB[pc + ui]
		end

		if isDup and nups == 0 and env == ctx.env then
			return function(stack: Stack, ts: ThreadState): any
				local cache = ctx.dupClosureCache
				if cache == nil then
					cache = {}
					ctx.dupClosureCache = cache
				end
				local existing = (cache :: { [number]: (...any) -> ...any })[childFid]
				if existing ~= nil then
					stack[a] = existing
					return cont
				end
				if ctx.maxMemoryBytes ~= nil then
					ts.fPc[ts.depth] = pc
					chargeMemory(ctx, 64)
				end
				local fn = instantiateClosure(ctx, childProto, EMPTY_UPVALS, env, childMut);
				(cache :: { [number]: (...any) -> ...any })[childFid] = fn
				stack[a] = fn
				return cont
			end
		elseif nups == 0 then
			return function(stack: Stack, ts: ThreadState): any
				if ctx.maxMemoryBytes ~= nil then
					ts.fPc[ts.depth] = pc
					chargeMemory(ctx, 64)
				end
				stack[a] = instantiateClosure(ctx, childProto, EMPTY_UPVALS, env, childMut)
				return cont
			end
		elseif nups == 1 and not isDup then
			local ct1, cr1, mut1 = capTypes[1], capRegs[1], childMut[1]
			local sameEnv = env == ctx.env
			local childIdx = childProto.id + 1
			if ct1 == LCT_REF then
				return function(stack: Stack, ts: ThreadState): any
					local d = ts.depth
					if ctx.maxMemoryBytes ~= nil then
						ts.fPc[d] = pc
						chargeMemory(ctx, 80)
					end
					local count = ts.fOpenUvCount[d] or 0
					local uv1: Upval
					if count == 0 then
						local regs = ts.fOpenUvRegs[d]
						local objs = ts.fOpenUvObjs[d]
						local regsTbl: { number }
						local objsTbl: { Upval }
						if regs == nil or objs == nil then
							regsTbl, objsTbl = {}, {}
							ts.fOpenUvRegs[d], ts.fOpenUvObjs[d] = regsTbl, objsTbl
						else
							regsTbl, objsTbl = regs, objs
						end
						uv1 = { stack, cr1 }
						regsTbl[1], objsTbl[1], ts.fOpenUvCount[d], ts.fHasOpenUv[d] = cr1, uv1, 1, true
					else
						uv1 = getOpenUpval(ts, d, cr1)
					end
					local meta: ClosureMeta = {
						ctx = ctx,
						proto = childProto,
						pdata = ctx.predecoded[childIdx],
						tproto = if sameEnv then ctx.threadedProtos[childIdx] else nil,
						upvals = { uv1 },
						upvalMutable = childMut,
						env = env,
						closure = nil,
					}
					local function fn(...: any): ...any
						return invokeClosure(meta, ...)
					end
					meta.closure = fn
					closureMeta[fn] = meta
					stack[a] = fn
					return cont
				end
			elseif ct1 == LCT_VAL and not mut1 and cr1 ~= a then
				return function(stack: Stack, ts: ThreadState): any
					if ctx.maxMemoryBytes ~= nil then
						ts.fPc[ts.depth] = pc
						chargeMemory(ctx, 80)
					end
					local meta: ClosureMeta = {
						ctx = ctx,
						proto = childProto,
						pdata = ctx.predecoded[childIdx],
						tproto = if sameEnv then ctx.threadedProtos[childIdx] else nil,
						upvals = { stack[cr1] },
						upvalMutable = childMut,
						env = env,
						closure = nil,
					}
					local function fn(...: any): ...any
						return invokeClosure(meta, ...)
					end
					meta.closure = fn
					closureMeta[fn] = meta
					stack[a] = fn
					return cont
				end
			end
		end
		-- General N-upvalue closure spawn (assign stack[a] BEFORE capturing so self-capture LCT_VAL reads fn!)
		return function(stack: Stack, ts: ThreadState): any
			local d = ts.depth
			local curMeta = ts.fMeta[d]
			local curUpvals = curMeta.upvals
			local curMut = curMeta.upvalMutable
			if isDup and curMeta.env == ctx.env then
				local cache = ctx.dupClosureCache
				local cachedFn = if cache ~= nil then cache[childFid] else nil
				if cachedFn ~= nil then
					local kclMeta = closureMeta[cachedFn]
					local ok = kclMeta ~= nil and kclMeta.env == env and kclMeta.upvalMutable == childMut
					if ok and kclMeta ~= nil then
						local kclUpvals = kclMeta.upvals
						for ui = 1, nups do
							local ct, cr, isMut = capTypes[ui], capRegs[ui], childMut[ui]
							local prevU = kclUpvals[ui]
							if ct == LCT_VAL then
								if isMut then
									ok = false
								else
									local curV = if cr == a then cachedFn else stack[cr]
									ok = rawequal(prevU, curV)
										and (
											type(curV) ~= "number"
											or curV ~= 0
											or (1 / (prevU :: number)) == (1 / (curV :: number))
										)
								end
							elseif ct == LCT_REF then
								ok = false
							else -- LCT_UPVAL
								local srcU = curUpvals[cr]
								local srcIsMut = curMut == nil or curMut[cr]
								if isMut and srcIsMut then
									ok = prevU == srcU
								elseif not isMut and not srcIsMut then
									ok = rawequal(prevU, srcU)
										and (
											type(srcU) ~= "number"
											or srcU ~= 0
											or (1 / (prevU :: number)) == (1 / (srcU :: number))
										)
								else
									ok = false
								end
							end
							if not ok then
								break
							end
						end
					end
					if ok then
						stack[a] = cachedFn
						return cont
					end
				end
			end
			if ctx.maxMemoryBytes ~= nil then
				ts.fPc[d] = pc
				chargeMemory(ctx, 64 + nups * 16)
			end
			local newUpvals: { any } = table.create(nups)
			local fn = instantiateClosure(ctx, childProto, newUpvals, env, childMut)
			stack[a] = fn
			for ui = 1, nups do
				local ct, cr, isMut = capTypes[ui], capRegs[ui], childMut[ui]
				if ct == LCT_VAL then
					if isMut then
						local u: Upval = { false, 3, stack[cr], true }
						u[1], newUpvals[ui] = u, u
					else
						newUpvals[ui] = stack[cr]
					end
				elseif ct == LCT_REF then
					newUpvals[ui] = getOpenUpval(ts, d, cr)
				else -- LCT_UPVAL
					local srcUv = curUpvals[cr]
					local srcIsMut = curMut == nil or curMut[cr]
					if isMut and not srcIsMut then
						local u: Upval = { false, 3, srcUv, true }
						u[1], newUpvals[ui] = u, u
					elseif not isMut and srcIsMut then
						local boxed = srcUv :: Upval
						newUpvals[ui] = boxed[1][boxed[2]]
					else
						newUpvals[ui] = srcUv
					end
				end
			end
			if isDup and curMeta.env == ctx.env then
				local cache = ctx.dupClosureCache
				if cache == nil then
					cache = {}
					ctx.dupClosureCache = cache
				end
				if (cache :: { [number]: (...any) -> ...any })[childFid] == nil then
					local cTbl = cache :: { [number]: (...any) -> ...any }
					cTbl[childFid] = fn
				end
			end
			return cont
		end
	elseif op == VOP_GETVARARGS then
		local b = argB[pc]
		if b == 2 then -- 1 vararg
			return function(stack: Stack, ts: ThreadState): any
				stack[a] = ts.fVarargs[ts.depth][1]
				return cont
			end
		elseif b == 3 then -- 2 varargs
			local a1 = a + 1
			return function(stack: Stack, ts: ThreadState): any
				local va = ts.fVarargs[ts.depth]
				stack[a], stack[a1] = va[1], va[2]
				return cont
			end
		elseif b == 0 then -- open varargs
			return function(stack: Stack, ts: ThreadState): any
				local d = ts.depth
				local nva, va = ts.fNvarargs[d], ts.fVarargs[d]
				for i = 1, nva do
					stack[a + i - 1] = va[i]
				end
				ts.fTop[d] = a + nva
				return cont
			end
		else
			local cnt = b - 1
			return function(stack: Stack, ts: ThreadState): any
				local va = ts.fVarargs[ts.depth]
				for i = 1, cnt do
					stack[a + i - 1] = va[i]
				end
				return cont
			end
		end
	else
		-- Cold opcode delegation to Dispatch.stepColdOpcode
		return function(_stack: Stack, ts: ThreadState): any
			local d = ts.depth
			local g = getGuarded()
			if isGuarded then
				ts.ic, ts.thr = g.flushBeforeSlow(ts, d, pc, ts.ic + extraCost, bspArg, ts.thr)
			else
				ts.fPc[d] = pc
			end
			local np = getDispatch().stepColdOpcode(ts, d, pc, op, a)
			if hasLimits then
				ts.ic = ctx.insnCount
				ts.thr = g.computeCheckThreshold(ctx)
				if ctx.interrupted or ctx.budgetAbortErr ~= nil or ts.ic >= ts.thr then
					ts.ic, ts.thr = g.reloadBudget(ctx, ts, d, pc, ts.ic, np <= pc)
				end
			end
			local meta = ts.fMeta[d]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, np)
			end
			return opsByPc[np]
		end
	end
end

local function makeColdRuntime(hooks: ColdHooks)
	local getDispatch = hooks.getDispatch
	local instantiateClosure = hooks.instantiateClosure
	local computeModuleUpvalMutability = hooks.computeModuleUpvalMutability
	local pushCFrame = hooks.pushCFrame
	local popCFrame = hooks.popCFrame
	local pushEntryFrame = hooks.pushEntryFrame
	local runLoopRecovering = hooks.runLoopRecovering
	local unpackEntryResults = hooks.unpackEntryResults
	local unwindFrames = hooks.unwindFrames
	local shouldUseBytecode = hooks.shouldUseBytecode
	local checkCallLimit = hooks.checkCallLimit
	local stackOverflowMsg = hooks.stackOverflowMsg
	local EMPTY_UPVALS = hooks.EMPTY_UPVALS

	local function vmXpcall(fn: any, errHandler: any, ...: any): (boolean, ...any)
		if type(errHandler) ~= "function" then
			hostError(
				if errHandler == nil and select("#", ...) == 0
					then "missing argument #2 to 'xpcall' (function expected)"
					else "invalid argument #2 to 'xpcall' (function expected, got " .. typeofFn(errHandler) .. ")",
				0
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
		local ts = activeTs or RuntimeEnv.getThreadState()
		local entryDepth = ts.depth
		local callerCtx = if entryDepth >= 1
				and not ts.fIsCFrame[entryDepth]
				and ts.fMeta[entryDepth] ~= nil
			then ts.fMeta[entryDepth].ctx
			else nil
		local ctx = if meta ~= nil then meta.ctx else ts.fMeta[activeTopIdx].ctx
		local checkCtx = callerCtx or ctx
		errHandler = wrapExtractedValue(
			errHandler,
			ctx.resourceLimitWrappers or (if callerCtx then callerCtx.resourceLimitWrappers else nil)
		)
		local headroom = if ctx.effectiveCallLimit < math.huge
			then math.max(16, math.floor(ctx.effectiveCallLimit / 8))
			else 16
		local function callHandler(formatted: any): (any, unknown)
			local prevH = ts.callLimitHeadroom
			if headroom > prevH then
				ts.callLimitHeadroom = headroom
			end
			local hOk, hRes = pcall(errHandler, formatted)
			ts.callLimitHeadroom = prevH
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
			local earlyErr: unknown = if checkCallLimit(ts, ctx, entryDepth + 1, true)
				then stackOverflowMsg(ctx)
				else nil
			if earlyErr == nil then
				local pushOk, pushErr = pcall(pushEntryFrame, ts, meta, fn, ...)
				if not pushOk then
					unwindFrames(ts, entryDepth)
					local pAbort = getBudgetAbortErr(ctx) or getBudgetAbortErr(checkCtx)
					if pAbort ~= nil then
						error(pAbort, 0)
					end
					earlyErr = pushErr
				end
			end
			if earlyErr ~= nil then
				local topIdx = findNearestLuaFrame(ts, entryDepth)
				local hRes, hAbort = callHandler(
					if topIdx >= 1
						then formatVmError(ts, topIdx, earlyErr, false)
						else string.format(
							"%s:%d: %s",
							ctx.shortSrc,
							meta.proto.linedefined or 0,
							tostring(earlyErr)
						)
				)
				clearErrorState()
				if hAbort ~= nil then
					error(hAbort, 0)
				end
				return false, hRes
			end
		end

		local prevCap, prevSnap, prevIns = ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth
		ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth, ts.xpcallCaptureDepth = nil, 0, prevCap + 1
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
			local activeTop = findNearestLuaFrame(ts)
			local hRes, hAbort =
				callHandler(if activeTop >= 1 then formatVmError(ts, activeTop, rawErr, false) else rawErr)
			abortedErr = hAbort or abortedErr
			return hRes
		end
		local results: { [number]: any, n: number }
		if meta ~= nil then
			local runRec = if shouldUseBytecode(meta.ctx) then getDispatch().runLoopRecovering else runLoopRecovering
			results = table.pack(xpcall(function(): ...unknown
				local ok, r1, r2, overrideErr = runRec(ts, entryDepth)
				if ok then
					return unpackEntryResults(ts, r1, r2)
				end
				error(if overrideErr ~= nil then overrideErr else r1, 0)
			end, wrappedHandler))
		else
			local innerCd = if type(fn) == "function" then pushCFrame(ts, fn, nil) else 0
			results = table.pack(hostXpcall(fn, wrappedHandler, ...))
			if innerCd > 0 then
				popCFrame(ts, entryDepth, innerCd)
			end
		end
		ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth = prevCap, prevSnap, prevIns
		clearErrorState()
		if abortedErr ~= nil or not results[1] then
			if meta ~= nil then
				unwindFrames(ts, entryDepth)
			end
			if abortedErr ~= nil then
				error(abortedErr, 0)
			end
			return false, results[2]
		end
		return true, table.unpack(results, 2, results.n)
	end

	local RL_KEYS =
		string.split("maxStringLength maxTableSize maxBufferSize maxPatternLength maxPatternSteps maxMemoryBytes", " ")
	local CLONE_OPTS =
		"instructionLimit:insnLimit callLimit:callLimit timeout:timeout interruptInterval:interruptInterval interrupt:interrupt getGlobal:getGlobal setGlobal:setGlobal safeEnv:safeEnvOpt onCall:onCall onReturn:onReturn onLine:onLine onBreak:onBreak"

	local function cloneFunction(fn: (...any) -> ...any, loadOpts: LoadOptions?): ((...any) -> ...any)?
		if loadOpts ~= nil then
			if type(loadOpts) ~= "table" then
				RuntimeEnv.argError("cloneFunction options must be a table", 3)
			end
			RuntimeEnv.validateLoadOptions(loadOpts, 4)
		end
		local meta = RuntimeEnv.getClosureMeta(fn)
		if not meta then
			return nil
		end
		local origCtx = meta.ctx
		local upvals: { any } = if meta.proto.nups == 0 then EMPTY_UPVALS else table.clone(meta.upvals)
		if
			loadOpts == nil
			and not origCtx.isGuarded
			and origCtx.getGlobal == nil
			and origCtx.setGlobal == nil
			and not shouldUseBytecode(origCtx)
		then
			local direct = require("./Direct")
			if direct.canUseDirect(origCtx) then
				return direct.instantiateClosure(origCtx, meta.proto, upvals, meta.env)
			end
			return instantiateClosure(origCtx, meta.proto, upvals, meta.env, meta.upvalMutable)
		end
		local optEnv = if loadOpts ~= nil then loadOpts.env else nil
		if optEnv ~= nil and type(optEnv) ~= "table" then
			RuntimeEnv.argError("invalid env table", 3)
		end
		local env, mergedRl: any = optEnv or meta.env, if loadOpts ~= nil then loadOpts.resourceLimits else nil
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
			if loadOpts ~= nil and loadOpts.name ~= nil
				then RuntimeEnv.formatChunkSrc(loadOpts.name)
				else origCtx.shortSrc,
			env,
			RuntimeEnv.computeSafeRootsMask(env, typedOpts),
			(optEnv ~= nil) or origCtx.needsHostWrappers or (typedOpts.getGlobal ~= nil),
			typedOpts
		)
		local protoIdx = meta.proto.id + 1
		local tmpl = newCtx.templates[protoIdx] or Verifier.predecodeProtoTemplate(meta.proto)
		newCtx.templates[protoIdx], newCtx.predecoded[protoIdx] =
			tmpl, Verifier.instantiatePredecoded(tmpl, meta.proto, env, newCtx.safeRootsMask)
		if shouldUseBytecode(newCtx) then
			local boxed: { any }
			if meta.proto.nups == 0 then
				boxed = EMPTY_UPVALS
			elseif meta.upvalMutable ~= nil then
				local srcMut = meta.upvalMutable
				boxed = table.create(meta.proto.nups)
				for i = 1, meta.proto.nups do
					boxed[i] = if srcMut[i] then upvals[i] else { { upvals[i] } :: any, 1 }
				end
			else
				boxed = upvals
			end
			return getDispatch().instantiateClosure(newCtx, meta.proto, boxed, env)
		end
		local mutMap = computeModuleUpvalMutability(newCtx)
		local targetMut = mutMap[meta.proto.id + 1]
		-- Normalize upvals if source had different mutability representation (e.g. boxed -> unboxed or vice versa)
		if meta.proto.nups > 0 and meta.upvalMutable ~= targetMut then
			local srcMut = meta.upvalMutable
			local norm = table.create(meta.proto.nups)
			for i = 1, meta.proto.nups do
				local srcBoxed = srcMut == nil or srcMut[i]
				local dstBoxed = targetMut[i]
				if srcBoxed == dstBoxed then
					norm[i] = upvals[i]
				elseif srcBoxed and not dstBoxed then
					local uv = upvals[i]
					norm[i] = uv[1][uv[2]]
				else
					norm[i] = { { upvals[i] } :: any, 1 }
				end
			end
			upvals = norm
		end
		local direct = require("./Direct")
		if direct.canUseDirect(newCtx) then
			return direct.instantiateClosure(newCtx, meta.proto, upvals, env)
		end
		return instantiateClosure(newCtx, meta.proto, upvals, env, targetMut)
	end

	return {
		vmXpcall = vmXpcall,
		cloneFunction = cloneFunction,
	}
end

return table.freeze({
	lowerColdVop = lowerColdVop,
	makeColdRuntime = makeColdRuntime,
})
