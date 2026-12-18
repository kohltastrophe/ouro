--!strict
--!native
--!optimize 2
-- Lazy-loaded hot opcode lowering & proto compiler for the block-threaded VM.
-- Split out of Threaded.luau so require("@ouro").VM skips lowering compilation until first execution.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeDefs = require("../../Internal/BytecodeDefs")
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../../Types")

type Proto = Types.Proto
type Upval = RuntimeEnv.Upval
type PredecodedProto = RuntimeEnv.PredecodedProto
type ModuleContext = RuntimeEnv.ModuleContext
type ClosureMeta = RuntimeEnv.ClosureMeta
type ThreadState = RuntimeEnv.ThreadState
type Stack = { [number]: any }
type Operation = (stack: Stack, ts: ThreadState) -> any
type CompiledProto = {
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
	isSingleRet: boolean,
	pdata: PredecodedProto,
}

export type LowerHooks = {
	getDispatch: () -> any,
	getGuarded: () -> any,
	getCold: () -> any,
	getColdHooks: () -> any,
	getPredecoded: (ctx: ModuleContext, proto: Proto) -> PredecodedProto,
	computeModuleUpvalMutability: (ctx: ModuleContext) -> { [number]: { boolean } },
	getCompiledProto: (ctx: ModuleContext, proto: Proto, env: { [any]: any }) -> CompiledProto,
	recompileAtPc: (ctx: ModuleContext, meta: ClosureMeta, pc: number) -> Operation,
	closeUpvals: (ts: ThreadState, depth: number, fromReg: number) -> (),
	clearFrameVarargs: (ts: ThreadState, d: number) -> (),
	pushThreadedCallee: (...any) -> any,
	execCallFallback: (...any) -> any,
	execReturnGeneral: (ts: ThreadState, stack: Stack, pc: number, a: number, retB: number) -> Operation?,
	execBinarySlowOrMm: (...any) -> any,
	wrapVal: (ctx: ModuleContext, v: any, wr: { [unknown]: unknown }?, markTable: boolean) -> any,
	EMPTY_VARARGS: { [number]: any },
	SWITCH: any,
	MAX_ACTIVE_STACK_SLOTS: number,
}

local VOP = RuntimeEnv.VOP
local VOP_MOVE, VOP_LOADN, VOP_LOADK = VOP.MOVE, VOP.LOADN, VOP.LOADK
local VOP_ADDK, VOP_SUBK, VOP_MULK, VOP_MODK = VOP.ADDK, VOP.SUBK, VOP.MULK, VOP.MODK
local VOP_FORNLOOP, VOP_GETTABLEKS, VOP_SETTABLEKS = VOP.FORNLOOP, VOP.GETTABLEKS, VOP.SETTABLEKS
local VOP_CALL, VOP_NAMECALL_CALL, VOP_GETTABLEKS_CALL, VOP_GETIMPORT_CALL, VOP_RETURN =
	VOP.CALL, VOP.NAMECALL_CALL, VOP.GETTABLEKS_CALL, VOP.GETIMPORT_CALL, VOP.RETURN
local VOP_ADD, VOP_LOADN_JUMPIFCMP, VOP_ADDK_FORNLOOP, VOP_ADD_FORNLOOP =
	VOP.ADD, VOP.LOADN_JUMPIFCMP, VOP.ADDK_FORNLOOP, VOP.ADD_FORNLOOP
local VOP_AFFINE_K, VOP_ADDK_JUMPBACK, VOP_GETTABLE_JUMPIFCMP = VOP.AFFINE_K, VOP.ADDK_JUMPBACK, VOP.GETTABLE_JUMPIFCMP
local VOP_JUMPIFNOT, VOP_JUMPIF, VOP_JUMP, VOP_JUMPBACK = VOP.JUMPIFNOT, VOP.JUMPIF, VOP.JUMP, VOP.JUMPBACK
local VOP_GETIMPORT, VOP_GETTABLE, VOP_GETTABLEN, VOP_SETTABLE, VOP_SETTABLEN =
	VOP.GETIMPORT, VOP.GETTABLE, VOP.GETTABLEN, VOP.SETTABLE, VOP.SETTABLEN
local VOP_SUB, VOP_MUL, VOP_MOD, VOP_DIV, VOP_POW, VOP_IDIV = VOP.SUB, VOP.MUL, VOP.MOD, VOP.DIV, VOP.POW, VOP.IDIV
local VOP_JUMPIFLT, VOP_JUMPIFLE, VOP_JUMPIFEQ, VOP_JUMPIFNOTEQ, VOP_JUMPIFNOTLE, VOP_JUMPIFNOTLT =
	VOP.JUMPIFLT, VOP.JUMPIFLE, VOP.JUMPIFEQ, VOP.JUMPIFNOTEQ, VOP.JUMPIFNOTLE, VOP.JUMPIFNOTLT
local VOP_GETUPVAL, VOP_SETUPVAL = VOP.GETUPVAL, VOP.SETUPVAL
local VOP_NEWCLOSURE, VOP_DUPCLOSURE, VOP_CLOSEUPVALS, VOP_FORGLOOP =
	VOP.NEWCLOSURE, VOP.DUPCLOSURE, VOP.CLOSEUPVALS, VOP.FORGLOOP
local VOP_FORNPREP, VOP_FORGPREP, VOP_FASTPCALL = VOP.FORNPREP, VOP.FORGPREP, VOP.FASTPCALL
local VOP_LOADNIL, VOP_LOADB, VOP_DIVK, VOP_POWK, VOP_IDIVK = VOP.LOADNIL, VOP.LOADB, VOP.DIVK, VOP.POWK, VOP.IDIVK
local VOP_PREPVARARGS, VOP_JUMPXEQKNIL, VOP_JUMPXEQKS = VOP.PREPVARARGS, VOP.JUMPXEQKNIL, VOP.JUMPXEQKS
local VOP_FORGPREP_INEXT, VOP_FORGPREP_NEXT, VOP_NOP, VOP_COVERAGE =
	VOP.FORGPREP_INEXT, VOP.FORGPREP_NEXT, VOP.NOP, VOP.COVERAGE
local VOP_FORNLOOP_SLOW, VOP_JUMPX, VOP_CMPPROTO = VOP.FORNLOOP_SLOW, VOP.JUMPX, VOP.CMPPROTO

local OP_LENGTHS = BytecodeDefs.opLengths
local typeofFn: (any) -> string = (typeof or type) :: any
local closureMeta = RuntimeEnv.closureMeta
local wrapExtractedValue = RuntimeEnv.wrapExtractedValue
local hostPcall = RuntimeEnv.hostPcall
local resolveLiveMetatable, HOST_WRAPPERS, envContexts, cleanVmEnvs =
	RuntimeEnv.resolveLiveMetatable, RuntimeEnv.HOST_WRAPPERS, RuntimeEnv.envContexts, RuntimeEnv.cleanVmEnvs
local resolveShadowedInstanceMethod = RuntimeEnv.resolveShadowedInstanceMethod

-- Pure, non-yielding, non-reentrant host stdlib functions that can run directly inside
-- ThreadedLower VOP_CALL / VOP_NAMECALL_CALL when write limits, resource limits, and debug hooks are inactive.
local PURE_HOST_FNS: { [any]: boolean } = {}
do
	local function addLib(lib: any, names: string)
		if type(lib) == "table" then
			for name in string.gmatch(names, "%S+") do
				local fn = lib[name]
				if type(fn) == "function" then
					PURE_HOST_FNS[fn] = true
				end
			end
		end
	end
	addLib(string, "byte sub len find match lower upper reverse rep format char split")
	addLib(
		math,
		"abs acos asin atan atan2 ceil cos cosh deg exp floor fmod frexp ldexp log log10 max min modf pow rad round sign sin sinh sqrt tan tanh clamp lerp isnan isinf isfinite"
	)
	addLib(
		bit32,
		"arshift band bnot bor btest bxor byteswap countlz countrz extract lrotate lshift replace rrotate rshift"
	)
	if buffer ~= nil then
		addLib(
			buffer,
			"readi8 readu8 readi16 readu16 readi32 readu32 readf32 readf64 writei8 writeu8 writei16 writeu16 writei32 writeu32 writef32 writef64 len"
		)
	end
	if vector ~= nil then
		addLib(vector, "create magnitude normalize cross dot floor ceil abs sign clamp min max lerp")
	end
	PURE_HOST_FNS[tonumber] = true
	PURE_HOST_FNS[type] = true
	PURE_HOST_FNS[typeofFn] = true
	PURE_HOST_FNS[rawget] = true
	PURE_HOST_FNS[rawequal] = true
	PURE_HOST_FNS[rawlen] = true
	table.freeze(PURE_HOST_FNS)
end

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local function makeCompiler(hooks: LowerHooks)
	local getGuarded = hooks.getGuarded
	local getCold = hooks.getCold
	local coldHooks = hooks.getColdHooks()
	local getPredecoded = hooks.getPredecoded
	local computeModuleUpvalMutability = hooks.computeModuleUpvalMutability
	local getCompiledProto = hooks.getCompiledProto
	local recompileAtPc = hooks.recompileAtPc
	local closeUpvals = hooks.closeUpvals
	local clearFrameVarargs = hooks.clearFrameVarargs
	local pushThreadedCallee = hooks.pushThreadedCallee
	local execCallFallback = hooks.execCallFallback
	local execReturnGeneral = hooks.execReturnGeneral
	local execBinarySlowOrMm = hooks.execBinarySlowOrMm
	local EMPTY_VARARGS = hooks.EMPTY_VARARGS
	local SWITCH = hooks.SWITCH
	local DIRECT_CALL: any = {}
	local DIRECT_RET1: any = {}
	local MAX_ACTIVE_STACK_SLOTS = hooks.MAX_ACTIVE_STACK_SLOTS

	local function allocCalleeStack(ts: ThreadState, nd: number, maxstack: number): Stack
		local cap = if maxstack <= 16 then 16 elseif maxstack <= 32 then 32 else maxstack
		local s = table.create(cap)
		ts.fStack[nd], ts.fStackCap[nd] = s, cap
		ts.fIsCFrame[nd], ts.fIsPcall[nd], ts.fHasOpenUv[nd], ts.fNvarargs[nd], ts.fOpenUvCount[nd] =
			false, false, false, 0, 0
		ts.fVarargs[nd] = EMPTY_VARARGS
		return s
	end

	local function finishSubcall(ts: ThreadState, d: number, resOp: any): any
		if resOp == SWITCH then
			return if ts.depth == d then ts.nextOp else SWITCH
		elseif resOp == nil then
			return nil
		end
		ts.nextOp = resOp
		return SWITCH
	end

	local function vopStep(pdata: PredecodedProto, proto: Proto, protos: { Proto }, pc: number): number
		local op = pdata.ops[pc]
		if op == VOP_NAMECALL_CALL or op == VOP_GETTABLEKS_CALL or op == VOP_GETIMPORT_CALL then
			local callPc = pc + 2
			return pdata.argD[callPc] - pc
		elseif op == VOP_LOADN_JUMPIFCMP or op == VOP_GETTABLE_JUMPIFCMP then
			return 3
		elseif op == VOP_ADDK_FORNLOOP or op == VOP_ADD_FORNLOOP or op == VOP_AFFINE_K or op == VOP_ADDK_JUMPBACK then
			return 2
		elseif op == VOP_NEWCLOSURE or op == VOP_DUPCLOSURE then
			local childFid = pdata.argD[pc]
			return 1 + protos[childFid + 1].nups
		end
		local rawOp = bit32.band(proto.code[pc], 0xff)
		return OP_LENGTHS[rawOp] or 1
	end

	-- Lower a single VOP at `pc` (also used as exact single-op OSR bailout target).
	local function lowerSingleVop(
		ctx: ModuleContext,
		proto: Proto,
		pdata: PredecodedProto,
		env: { [any]: any },
		upvalMutable: { boolean },
		opsByPc: { [number]: Operation },
		pending: { [number]: { (Operation) -> () } },
		refsByPc: { [number]: { (Operation) -> () } },
		resolveAlias: (number) -> number,
		pc: number,
		nextPc: number,
		compiledEpoch: number,
		selfCompiledRef: { CompiledProto? },
		blockCost: number,
		chain: boolean,
		isSingleRetProto: boolean
	): Operation
		local ops, argA, argB, argC, argD, auxVal =
			pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
		local op, a = ops[pc], argA[pc]
		local hasLimits = ctx.hasLimits
		local hasWriteLimits = ctx.hasWriteLimits
		local needsWrap = ctx.needsHostWrappers
		local wr = ctx.resourceLimitWrappers
		local bspArg = if hasLimits then pc else 0
		local extraCost = if hasLimits and blockCost > 1 then blockCost - 1 else 0

		local function bindSlot(slotPc: number, setter: (Operation) -> (), trackRef: boolean)
			if trackRef then
				local rlist = refsByPc[slotPc]
				if rlist == nil then
					refsByPc[slotPc] = { setter }
				else
					rlist[#rlist + 1] = setter
				end
			end
			local existing = opsByPc[slotPc]
			if existing ~= nil then
				setter(existing)
				return
			end
			local plist = pending[slotPc]
			if plist == nil then
				pending[slotPc] = { setter }
			else
				plist[#plist + 1] = setter
			end
		end
		-- Bind a normal control-flow continuation (follows transparent aliases & receives fusion/loop overrides).
		local function bindTarget(tpc: number, setter: (Operation) -> ())
			bindSlot(resolveAlias(tpc), setter, true)
		end

		-- Bind an exact single-op OSR bailout target (never bypassed or replaced by fusion/loop overrides).
		local function bindExact(tpc: number, setter: (Operation) -> ())
			bindSlot(tpc, setter, false)
		end

		local function reloadBackedgeAndCheck(
			ts: ThreadState,
			bpc: number,
			ic: number,
			targetPc: number,
			targetOp: Operation
		): any
			ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, bpc, ic, true)
			local meta = ts.fMeta[ts.depth]
			if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
				return recompileAtPc(ctx, meta, targetPc)
			end
			return targetOp
		end
		local function inlineBackedgeBudget(ts: ThreadState, bpc: number, cost: number)
			local ic = ts.ic + cost
			if ic >= ts.thr then
				ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, bpc, ic, true)
			else
				ts.ic = ic
			end
		end

		local cont: Operation = nil :: any
		if nextPc <= #proto.code then
			bindTarget(nextPc, function(f: Operation)
				cont = f
			end)
		end

		-- Eliminated no-ops / direct jumps (normal predecessors bypass via aliasOf; this op is only for OSR resume)
		if op == VOP_NOP or op == VOP_PREPVARARGS then
			if cont ~= nil then
				return cont
			end
			return function(): any
				return cont
			end
		elseif op == VOP_JUMP then
			local target = argD[pc]
			local tCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				tCont = f
			end)
			if hasLimits and target <= pc then
				return function(_stack: Stack, ts: ThreadState): any
					local ic = ts.ic + blockCost
					if ic >= ts.thr then
						return reloadBackedgeAndCheck(ts, pc, ic, target, tCont)
					end
					ts.ic = ic
					return tCont
				end
			end
			if tCont ~= nil and target ~= pc then
				return tCont
			end
			return function(): any
				return tCont
			end
		elseif op == VOP_JUMPBACK then
			local target = argD[pc]
			local tCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				tCont = f
			end)
			if hasLimits then
				return function(_stack: Stack, ts: ThreadState): any
					local ic = ts.ic + blockCost
					if ic >= ts.thr then
						return reloadBackedgeAndCheck(ts, pc, ic, target, tCont)
					end
					ts.ic = ic
					return tCont
				end
			end
			if tCont ~= nil and target ~= pc then
				return tCont
			end
			return function(): any
				return tCont
			end
		elseif op == VOP_MOVE then
			local b = argB[pc]
			if chain then
				return function(stack: Stack, ts: ThreadState): any
					stack[a] = stack[b]
					return cont(stack, ts)
				end
			end
			return function(stack: Stack): any
				stack[a] = stack[b]
				return cont
			end
		elseif op == VOP_LOADN then
			local n = argD[pc]
			if chain then
				return function(stack: Stack, ts: ThreadState): any
					stack[a] = n
					return cont(stack, ts)
				end
			end
			return function(stack: Stack): any
				stack[a] = n
				return cont
			end
		elseif op == VOP_LOADK then
			local k = auxVal[pc]
			if chain then
				return function(stack: Stack, ts: ThreadState): any
					stack[a] = k
					return cont(stack, ts)
				end
			end
			return function(stack: Stack): any
				stack[a] = k
				return cont
			end
		elseif op == VOP_LOADNIL then
			if chain then
				return function(stack: Stack, ts: ThreadState): any
					stack[a] = nil
					return cont(stack, ts)
				end
			end
			return function(stack: Stack): any
				stack[a] = nil
				return cont
			end
		elseif op == VOP_LOADB then
			local bv = argB[pc] ~= 0
			local target = argC[pc]
			local bCont: Operation = nil :: any
			bindTarget(if target ~= pc + 1 then target else nextPc, function(f: Operation)
				bCont = f
			end)
			return function(stack: Stack): any
				stack[a] = bv
				return bCont
			end
		elseif op == VOP_GETUPVAL then
			local b = argB[pc]
			if not upvalMutable[b] then
				return function(stack: Stack, ts: ThreadState): any
					stack[a] = ts.fMeta[ts.depth].upvals[b]
					return if chain then cont(stack, ts) else cont
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local uv = ts.fMeta[ts.depth].upvals[b]
				stack[a] = uv[1][uv[2]]
				return if chain then cont(stack, ts) else cont
			end
		elseif op == VOP_SETUPVAL then
			local b = argB[pc]
			return function(stack: Stack, ts: ThreadState): any
				local uv = ts.fMeta[ts.depth].upvals[b]
				uv[1][uv[2]] = stack[a]
				return if chain then cont(stack, ts) else cont
			end
		elseif op == VOP_CLOSEUPVALS then
			return function(stack: Stack, ts: ThreadState): any
				local d = ts.depth
				if ts.fHasOpenUv[d] then
					local count = ts.fOpenUvCount[d]
					if count == 1 then
						local regs = ts.fOpenUvRegs[d] :: { number }
						local r1 = regs[1]
						if r1 >= a then
							local objs = ts.fOpenUvObjs[d] :: { Upval }
							local uv = objs[1]
							uv[3], uv[1], uv[2] = stack[r1], uv, 3
							regs[1], objs[1] = nil :: any, nil :: any
							ts.fOpenUvCount[d], ts.fHasOpenUv[d] = 0, false
						end
					else
						closeUpvals(ts, d, a)
					end
				end
				return cont
			end
		elseif
			op == VOP_ADDK
			or op == VOP_SUBK
			or op == VOP_MULK
			or op == VOP_MODK
			or op == VOP_DIVK
			or op == VOP_POWK
			or op == VOP_IDIVK
		then
			local b, k = argB[pc], auxVal[pc]
			local function slow(stack: Stack, ts: ThreadState, lhs: any): any
				local d = ts.depth
				local g = getGuarded()
				local res, nic, nthr = g.execArithSlow(ts, d, pc, op, lhs, k, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[a] = res
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
			if op == VOP_ADDK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs + k
						return if chain then cont(stack, ts) else cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_SUBK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs - k
						return if chain then cont(stack, ts) else cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_MULK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs * k
						return if chain then cont(stack, ts) else cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_MODK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs % k
						return if chain then cont(stack, ts) else cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_DIVK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs / k
						return if chain then cont(stack, ts) else cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_POWK then
				if k == 0.5 then
					return function(stack: Stack, ts: ThreadState): any
						local lhs = stack[b]
						if type(lhs) == "number" then
							stack[a] = if lhs == 0 then 0 else math.sqrt(lhs)
							return if chain then cont(stack, ts) else cont
						end
						return slow(stack, ts, lhs)
					end
				end
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs ^ k
						return if chain then cont(stack, ts) else cont
					end
					return slow(stack, ts, lhs)
				end
			else -- VOP_IDIVK
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs // k
						return if chain then cont(stack, ts) else cont
					end
					return slow(stack, ts, lhs)
				end
			end
		elseif
			op == VOP_ADD
			or op == VOP_SUB
			or op == VOP_MUL
			or op == VOP_MOD
			or op == VOP_DIV
			or op == VOP_POW
			or op == VOP_IDIV
		then
			local b, c = argB[pc], argC[pc]
			if op == VOP_ADD then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs + rhs
						return if chain then cont(stack, ts) else cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_SUB then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs - rhs
						return if chain then cont(stack, ts) else cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_MUL then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs * rhs
						return if chain then cont(stack, ts) else cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_MOD then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs % rhs
						return if chain then cont(stack, ts) else cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_DIV then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs / rhs
						return if chain then cont(stack, ts) else cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_POW then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs ^ rhs
						return if chain then cont(stack, ts) else cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			else -- VOP_IDIV
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs // rhs
						return if chain then cont(stack, ts) else cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			end
		elseif op == VOP_GETTABLEKS then
			local b, k = argB[pc], auxVal[pc]
			if not needsWrap then
				return function(stack: Stack, ts: ThreadState): any
					local tbl = stack[b]
					if type(tbl) == "table" and tbl ~= env then
						local val = rawget(tbl, k)
						if val ~= nil then
							stack[a] = val
							return if chain then cont(stack, ts) else cont
						end
						local mt = resolveLiveMetatable(tbl)
						if mt ~= nil then
							local idx = rawget(mt, "__index")
							if type(idx) == "table" then
								local v2 = rawget(idx :: { [any]: unknown }, k)
								if v2 ~= nil then
									stack[a] = v2
									return if chain then cont(stack, ts) else cont
								end
							end
						elseif getmetatable(tbl :: any) == nil then
							stack[a] = nil
							return if chain then cont(stack, ts) else cont
						end
					end
					local d = ts.depth
					local g = getGuarded()
					local val, nic, nthr = g.execGetTableSlow(ts, d, pc, tbl, k, ts.ic + extraCost, bspArg, ts.thr)
					ts.ic, ts.thr = nic, nthr
					stack[a] = val
					local meta = ts.fMeta[d]
					if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
						return recompileAtPc(ctx, meta, nextPc)
					end
					return cont
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local tbl = stack[b]
				if type(tbl) == "table" and tbl ~= env then
					local val = rawget(tbl, k)
					if val == nil then
						local mt = resolveLiveMetatable(tbl)
						if mt ~= nil then
							local idx = rawget(mt, "__index")
							val = if type(idx) == "table" then rawget(idx :: { [any]: unknown }, k) else nil
						elseif getmetatable(tbl :: any) == nil then
							stack[a] = nil
							return if chain then cont(stack, ts) else cont
						end
					end
					if val ~= nil then
						if needsWrap and (type(val) == "function" or type(val) == "table") then
							val = wrapExtractedValue(val, wr)
						end
						stack[a] = val
						return if chain then cont(stack, ts) else cont
					end
				end
				local d = ts.depth
				local g = getGuarded()
				local val, nic, nthr = g.execGetTableSlow(ts, d, pc, tbl, k, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[a] = val
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		elseif op == VOP_SETTABLEKS then
			local b, k, invFlag = argB[pc], auxVal[pc], argC[pc]
			if invFlag == 0 and not hasWriteLimits then
				return function(stack: Stack, ts: ThreadState): any
					local tbl, val = stack[b], stack[a]
					if
						type(tbl) == "table"
						and tbl ~= env
						and ((type(val) ~= "table" and type(val) ~= "function" and type(val) ~= "userdata") or (envContexts[tbl] == nil and cleanVmEnvs[tbl] == nil))
						and not table.isfrozen(tbl)
						and (rawget(tbl, k) ~= nil or getmetatable(tbl :: any) == nil)
					then
						tbl[k] = val
						return if chain then cont(stack, ts) else cont
					end
					local d = ts.depth
					local g = getGuarded()
					ts.ic, ts.thr =
						g.execSetTableSlow(ts, d, pc, tbl, k, val, invFlag, ts.ic + extraCost, bspArg, ts.thr)
					local meta = ts.fMeta[d]
					if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
						return recompileAtPc(ctx, meta, nextPc)
					end
					return cont
				end
			elseif invFlag == 0 then
				return function(stack: Stack, ts: ThreadState): any
					local tbl, val = stack[b], stack[a]
					if
						type(tbl) == "table"
						and tbl ~= env
						and envContexts[tbl] == nil
						and cleanVmEnvs[tbl] == nil
						and not table.isfrozen(tbl)
						and rawget(tbl, k) ~= nil
					then
						tbl[k] = val
						return if chain then cont(stack, ts) else cont
					end
					local d = ts.depth
					local g = getGuarded()
					ts.ic, ts.thr =
						g.execSetTableSlow(ts, d, pc, tbl, k, val, invFlag, ts.ic + extraCost, bspArg, ts.thr)
					local meta = ts.fMeta[d]
					if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
						return recompileAtPc(ctx, meta, nextPc)
					end
					return cont
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local tbl, val = stack[b], stack[a]
				local d = ts.depth
				local g = getGuarded()
				ts.ic, ts.thr = g.execSetTableSlow(ts, d, pc, tbl, k, val, invFlag, ts.ic + extraCost, bspArg, ts.thr)
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		elseif op == VOP_GETTABLE or op == VOP_GETTABLEN then
			local b = argB[pc]
			local isDyn = op == VOP_GETTABLE
			local c = argC[pc]
			return function(stack: Stack, ts: ThreadState): any
				local tbl, k = stack[b], if isDyn then stack[c] else c
				if type(tbl) == "table" and tbl ~= env then
					local val = rawget(tbl, k)
					if val ~= nil then
						if needsWrap and (type(val) == "function" or type(val) == "table") then
							val = wrapExtractedValue(val, wr)
						end
						stack[a] = val
						return if chain then cont(stack, ts) else cont
					elseif getmetatable(tbl :: any) == nil then
						stack[a] = nil
						return if chain then cont(stack, ts) else cont
					end
				end
				local d = ts.depth
				local g = getGuarded()
				local val, nic, nthr = g.execGetTableSlow(ts, d, pc, tbl, k, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[a] = val
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		elseif op == VOP_SETTABLE or op == VOP_SETTABLEN then
			local b, c = argB[pc], argC[pc]
			local isDyn = op == VOP_SETTABLE
			if not hasWriteLimits then
				return function(stack: Stack, ts: ThreadState): any
					local tbl, k, val = stack[b], if isDyn then stack[c] else c, stack[a]
					if
						type(tbl) == "table"
						and (not isDyn or (type(k) == "number" and k == k and tbl ~= env))
						and ((type(val) ~= "table" and type(val) ~= "function" and type(val) ~= "userdata") or (tbl ~= env and envContexts[tbl] == nil and cleanVmEnvs[tbl] == nil))
						and not table.isfrozen(tbl)
						and (rawget(tbl, k) ~= nil or getmetatable(tbl :: any) == nil)
					then
						tbl[k] = val
						return if chain then cont(stack, ts) else cont
					end
					local d = ts.depth
					local g = getGuarded()
					ts.ic, ts.thr = g.execSetTableSlow(
						ts,
						d,
						pc,
						tbl,
						k,
						val,
						if isDyn then -1 else 0,
						ts.ic + extraCost,
						bspArg,
						ts.thr
					)
					local meta = ts.fMeta[d]
					if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
						return recompileAtPc(ctx, meta, nextPc)
					end
					return cont
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local tbl, k, val = stack[b], if isDyn then stack[c] else c, stack[a]
				if
					type(tbl) == "table"
					and tbl ~= env
					and envContexts[tbl] == nil
					and cleanVmEnvs[tbl] == nil
					and not table.isfrozen(tbl)
					and (not isDyn or (k ~= nil and k == k))
					and rawget(tbl, k) ~= nil
				then
					tbl[k] = val
					return if chain then cont(stack, ts) else cont
				end
				local d = ts.depth
				local g = getGuarded()
				ts.ic, ts.thr = g.execSetTableSlow(
					ts,
					d,
					pc,
					tbl,
					k,
					val,
					if isDyn then -1 else 0,
					ts.ic + extraCost,
					bspArg,
					ts.thr
				)
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		elseif op == VOP_GETIMPORT then
			local resolved = if ctx.safeenv then pdata.kVals[argD[pc]] else nil
			if resolved ~= nil then
				return function(stack: Stack, ts: ThreadState): any
					stack[a] = resolved
					return if chain then cont(stack, ts) else cont
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local d = ts.depth
				local g = getGuarded()
				local v, nic, nthr = g.execGuardedLookup(ts, d, pc, false, nil, nil, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[a] = v
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, nextPc)
				end
				return cont
			end
		elseif op == VOP_JUMPIFNOT or op == VOP_JUMPIF then
			local target = argD[pc]
			local takenCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				takenCont = f
			end)
			local backCheck = hasLimits and target <= pc
			if op == VOP_JUMPIFNOT then
				if backCheck then
					return function(stack: Stack, ts: ThreadState): any
						if not stack[a] then
							inlineBackedgeBudget(ts, pc, blockCost)
							return takenCont
						end
						return cont
					end
				end
				return function(stack: Stack): any
					if not stack[a] then
						return takenCont
					end
					return cont
				end
			end
			if backCheck then
				return function(stack: Stack, ts: ThreadState): any
					if stack[a] then
						inlineBackedgeBudget(ts, pc, blockCost)
						return takenCont
					end
					return cont
				end
			end
			return function(stack: Stack): any
				if stack[a] then
					return takenCont
				end
				return cont
			end
		elseif op >= VOP_JUMPIFLT and op <= VOP_JUMPIFNOTLT then
			local c, target = argC[pc], argD[pc]
			local takenCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				takenCont = f
			end)
			local backCheck = hasLimits and target <= pc
			local function slowCmp(ts: ThreadState, lhs: any, rhs: any): any
				local d = ts.depth
				local g = getGuarded()
				local taken, nic, nthr = g.execCompareSlow(ts, d, pc, op, lhs, rhs, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, if taken then target else nextPc)
				end
				if taken and backCheck then
					inlineBackedgeBudget(ts, pc, 1)
				end
				return if taken then takenCont else cont
			end
			if op == VOP_JUMPIFLT then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[a], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						if lhs < rhs then
							if backCheck then
								inlineBackedgeBudget(ts, pc, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowCmp(ts, lhs, rhs)
				end
			elseif op == VOP_JUMPIFLE then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[a], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						if lhs <= rhs then
							if backCheck then
								inlineBackedgeBudget(ts, pc, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowCmp(ts, lhs, rhs)
				end
			elseif op == VOP_JUMPIFEQ then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[a], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						if lhs == rhs then
							if backCheck then
								inlineBackedgeBudget(ts, pc, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowCmp(ts, lhs, rhs)
				end
			elseif op == VOP_JUMPIFNOTEQ then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[a], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						if lhs ~= rhs then
							if backCheck then
								inlineBackedgeBudget(ts, pc, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowCmp(ts, lhs, rhs)
				end
			elseif op == VOP_JUMPIFNOTLE then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[a], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						if not (lhs <= rhs) then
							if backCheck then
								inlineBackedgeBudget(ts, pc, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowCmp(ts, lhs, rhs)
				end
			else -- VOP_JUMPIFNOTLT
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[a], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						if not (lhs < rhs) then
							if backCheck then
								inlineBackedgeBudget(ts, pc, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowCmp(ts, lhs, rhs)
				end
			end
		elseif op == VOP_LOADN_JUMPIFCMP then
			local imm, b, sub, target = auxVal[pc], argB[pc], argC[pc], argD[pc]
			local takenCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				takenCont = f
			end)
			local backCheck = hasLimits and target <= pc + 1
			local slowNext: Operation = nil :: any
			bindExact(pc + 1, function(f: Operation)
				slowNext = f
			end)
			if sub == 0 then -- <
				return function(stack: Stack, ts: ThreadState): any
					stack[b] = imm
					local lhs = stack[a]
					if type(lhs) == "number" then
						if lhs < imm then
							if backCheck then
								inlineBackedgeBudget(ts, pc + 1, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowNext
				end
			elseif sub == 1 then -- <=
				return function(stack: Stack, ts: ThreadState): any
					stack[b] = imm
					local lhs = stack[a]
					if type(lhs) == "number" then
						if lhs <= imm then
							if backCheck then
								inlineBackedgeBudget(ts, pc + 1, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowNext
				end
			elseif sub == 4 then -- not <=
				return function(stack: Stack, ts: ThreadState): any
					stack[b] = imm
					local lhs = stack[a]
					if type(lhs) == "number" then
						if not (lhs <= imm) then
							if backCheck then
								inlineBackedgeBudget(ts, pc + 1, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowNext
				end
			elseif sub == 5 then -- not <
				return function(stack: Stack, ts: ThreadState): any
					stack[b] = imm
					local lhs = stack[a]
					if type(lhs) == "number" then
						if not (lhs < imm) then
							if backCheck then
								inlineBackedgeBudget(ts, pc + 1, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowNext
				end
			else -- == / ~= (rare; compiler prefers JUMPXEQKN)
				return function(stack: Stack, ts: ThreadState): any
					stack[b] = imm
					local lhs = stack[a]
					if type(lhs) == "number" then
						if if sub == 2 then lhs == imm else lhs ~= imm then
							if backCheck then
								inlineBackedgeBudget(ts, pc + 1, blockCost)
							end
							return takenCont
						end
						return cont
					end
					return slowNext
				end
			end
		elseif op == VOP_GETTABLE_JUMPIFCMP then
			local b, c, packed, target = argB[pc], argC[pc], auxVal[pc], argD[pc]
			local rhsReg, sub = bit32.band(packed, 511), bit32.rshift(packed, 9)
			local takenCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				takenCont = f
			end)
			local backCheck = hasLimits and target <= pc + 1
			local slowCmpCont: Operation = nil :: any
			bindExact(pc + 1, function(f: Operation)
				slowCmpCont = f
			end)
			return function(stack: Stack, ts: ThreadState): any
				local tbl, k = stack[b], stack[c]
				if type(tbl) == "table" and tbl ~= env then
					local val = rawget(tbl, k)
					if type(val) == "number" then
						stack[a] = val
						local rhs = stack[rhsReg]
						if type(rhs) == "number" then
							local taken = if sub == 0
								then val < rhs
								elseif sub == 1 then val <= rhs
								elseif sub == 2 then not (val <= rhs)
								else not (val < rhs)
							if taken then
								if backCheck then
									inlineBackedgeBudget(ts, pc + 1, blockCost)
								end
								return takenCont
							end
							return cont
						end
						return slowCmpCont
					end
				end
				local d = ts.depth
				local g = getGuarded()
				local v, nic, nthr = g.execGetTableSlow(ts, d, pc, tbl, k, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[a] = v
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, pc + 1)
				end
				return slowCmpCont
			end
		elseif op >= VOP_JUMPXEQKNIL and op <= VOP_JUMPXEQKS then
			local target, notFlag = argD[pc], argC[pc] ~= 0
			local takenCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				takenCont = f
			end)
			local backCheck = hasLimits and target <= pc
			if op == VOP_JUMPXEQKNIL then
				return function(stack: Stack, ts: ThreadState): any
					if (stack[a] == nil) ~= notFlag then
						if backCheck then
							inlineBackedgeBudget(ts, pc, blockCost)
						end
						return takenCont
					end
					return cont
				end
			end
			local k = auxVal[pc]
			return function(stack: Stack, ts: ThreadState): any
				if (stack[a] == k) ~= notFlag then
					if backCheck then
						inlineBackedgeBudget(ts, pc, blockCost)
					end
					return takenCont
				end
				return cont
			end
		elseif op == VOP_FORNPREP then
			local target = argD[pc]
			local exitCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				exitCont = f
			end)
			local a1, a2 = a + 1, a + 2
			return function(stack: Stack, ts: ThreadState): any
				local lim, step, init = stack[a], stack[a1], stack[a2]
				if type(lim) ~= "number" or type(step) ~= "number" or type(init) ~= "number" then
					local d = ts.depth
					if hasLimits then
						ts.ic += blockCost
						ctx.insnCount = ts.ic
						if ts.ic >= ts.thr then
							ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, d, pc, ts.ic, false)
						end
					end
					ts.fPc[d] = pc
					local rawInit, rawLim, rawStep = init, lim, step
					init = tonumber(rawInit)
					if init == nil then
						error("invalid 'for' initial value (number expected, got " .. typeofFn(rawInit) .. ")", 0)
					end
					lim = tonumber(rawLim)
					if lim == nil then
						error("invalid 'for' limit (number expected, got " .. typeofFn(rawLim) .. ")", 0)
					end
					step = tonumber(rawStep)
					if step == nil then
						error("invalid 'for' step (number expected, got " .. typeofFn(rawStep) .. ")", 0)
					end
					stack[a], stack[a1], stack[a2] = lim, step, init
				end
				if if step > 0 then init <= lim else lim <= init then
					return cont
				end
				if hasLimits and target <= pc then
					local ic = ts.ic + blockCost
					if ic >= ts.thr then
						return reloadBackedgeAndCheck(ts, pc, ic, target, exitCont)
					end
					ts.ic = ic
				end
				return exitCont
			end
		elseif op == VOP_FORNLOOP then
			local target = argD[pc]
			local loopCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				loopCont = f
			end)
			local a1, a2 = a + 1, a + 2
			if hasLimits then
				return function(stack: Stack, ts: ThreadState): any
					local step = stack[a1]
					local idx = stack[a2] + step
					stack[a2] = idx
					if if step > 0 then idx <= stack[a] else stack[a] <= idx then
						local ic = ts.ic + blockCost
						if ic >= ts.thr then
							return reloadBackedgeAndCheck(ts, pc, ic, target, loopCont)
						end
						ts.ic = ic
						return loopCont
					end
					return cont
				end
			end
			return function(stack: Stack): any
				local step = stack[a1]
				local idx = stack[a2] + step
				stack[a2] = idx
				if if step > 0 then idx <= stack[a] else stack[a] <= idx then
					return loopCont
				end
				return cont
			end
		elseif op == VOP_ADDK_FORNLOOP or op == VOP_ADD_FORNLOOP then
			local isK = op == VOP_ADDK_FORNLOOP
			local b, kOrC, fa, target =
				argB[pc], if isK then auxVal[pc] else argC[pc], if isK then argC[pc] else auxVal[pc], argD[pc]
			local loopCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				loopCont = f
			end)
			local slowNext: Operation = nil :: any
			bindExact(pc + 1, function(f: Operation)
				slowNext = f
			end)
			local fa1, fa2 = fa + 1, fa + 2
			local loopCost = blockCost + 1
			return function(stack: Stack, ts: ThreadState): any
				local lhs = stack[b]
				local rhs = if isK then kOrC else stack[kOrC]
				if type(lhs) == "number" and type(rhs) == "number" then
					stack[a] = lhs + rhs
					local step = stack[fa1]
					local idx = stack[fa2] + step
					stack[fa2] = idx
					if if step > 0 then idx <= stack[fa] else stack[fa] <= idx then
						if hasLimits then
							local ic = ts.ic + loopCost
							if ic >= ts.thr then
								return reloadBackedgeAndCheck(ts, pc + 1, ic, target, loopCont)
							end
							ts.ic = ic
						end
						return loopCont
					end
					return cont
				end
				local d = ts.depth
				local res, nic, nthr =
					getGuarded().execArithSlow(ts, d, pc, op, lhs, rhs, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[a] = res
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, pc + 1)
				end
				return slowNext
			end
		elseif op == VOP_ADDK_JUMPBACK then
			local b, k, target = argB[pc], auxVal[pc], argD[pc]
			local loopCont: Operation = nil :: any
			bindTarget(target, function(f: Operation)
				loopCont = f
			end)
			local slowNext: Operation = nil :: any
			bindExact(pc + 1, function(f: Operation)
				slowNext = f
			end)
			local loopCost = blockCost + 1
			return function(stack: Stack, ts: ThreadState): any
				local lhs = stack[b]
				if type(lhs) == "number" then
					stack[a] = lhs + k
					if hasLimits then
						local ic = ts.ic + loopCost
						if ic >= ts.thr then
							return reloadBackedgeAndCheck(ts, pc + 1, ic, target, loopCont)
						end
						ts.ic = ic
					end
					return loopCont
				end
				local d = ts.depth
				local res, nic, nthr =
					getGuarded().execArithSlow(ts, d, pc, op, lhs, k, ts.ic + extraCost, bspArg, ts.thr)
				ts.ic, ts.thr = nic, nthr
				stack[a] = res
				local meta = ts.fMeta[d]
				if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
					return recompileAtPc(ctx, meta, pc + 1)
				end
				return slowNext
			end
		elseif op == VOP_CALL or op == VOP_NAMECALL_CALL or op == VOP_GETTABLEKS_CALL or op == VOP_GETIMPORT_CALL then
			local callPc = if op == VOP_CALL then pc else (pc + 2)
			local b, nresults = argB[callPc], argC[callPc]
			local retPc = argD[callPc]
			local retCont: Operation = nil :: any
			bindTarget(retPc, function(f: Operation)
				retCont = f
			end)
			local callArgs = b - 1
			local fastCallAllowed = b > 0 and not ctx.hasDebugHooks and ctx.callLimit == nil

			-- Helper to emit fast in-VM call dispatch for a given (b, nresults)
			local function makeInVmCall(prefixOp: ((Stack, ThreadState) -> boolean)?): Operation
				if fastCallAllowed and callArgs >= 0 and callArgs <= 4 and (nresults == 0 or nresults == 1) then
					local a1, a2, a3, a4 = a + 1, a + 2, a + 3, a + 4
					local function pushFastArgsAndSwitch(
						stack: Stack,
						ts: ThreadState,
						d: number,
						fn: any,
						calleeMeta: ClosureMeta,
						ctp: CompiledProto,
						curRetCont: Operation
					): any
						local np = ctp.numparams
						local nva = if ctp.isvararg and callArgs > np then (callArgs - np) else 0
						local nd = d + 1
						local maxstack = ctp.maxstacksize
						local frameSlots = maxstack + nva
						if
							nd < 20000 + ts.callLimitHeadroom
							and ts.activeStackSlots + frameSlots <= MAX_ACTIVE_STACK_SLOTS
							and (nva == 0 or ctx.maxMemoryBytes == nil)
						then
							ts.fPc[d], ts.fRetPc[d], ts.fCallA[d], ts.fCallNRes[d], ts.fRetCont[d] =
								callPc, retPc, a, nresults, curRetCont
							local calleeStack = ts.fStack[nd]
							if calleeStack == nil or (ts.fStackCap[nd] or 0) < maxstack then
								calleeStack = allocCalleeStack(ts, nd, maxstack)
							else
								ts.fIsCFrame[nd], ts.fIsPcall[nd] = false, false
								if ctp.needsZero then
									table.clear(calleeStack)
								end
							end
							if callArgs == 0 then
								for i = 1, np do
									calleeStack[i] = nil
								end
							elseif callArgs == 1 then
								if np >= 1 then
									calleeStack[1] = stack[a1]
									for i = 2, np do
										calleeStack[i] = nil
									end
								end
							elseif callArgs == 2 then
								if np == 2 then
									calleeStack[1], calleeStack[2] = stack[a1], stack[a2]
								elseif np == 1 then
									calleeStack[1] = stack[a1]
								elseif np > 2 then
									calleeStack[1], calleeStack[2] = stack[a1], stack[a2]
									for i = 3, np do
										calleeStack[i] = nil
									end
								end
							elseif callArgs == 3 then
								if np == 3 then
									calleeStack[1], calleeStack[2], calleeStack[3] = stack[a1], stack[a2], stack[a3]
								elseif np == 2 then
									calleeStack[1], calleeStack[2] = stack[a1], stack[a2]
								elseif np == 1 then
									calleeStack[1] = stack[a1]
								elseif np > 3 then
									calleeStack[1], calleeStack[2], calleeStack[3] = stack[a1], stack[a2], stack[a3]
									for i = 4, np do
										calleeStack[i] = nil
									end
								end
							else -- callArgs == 4
								if np == 4 then
									calleeStack[1], calleeStack[2], calleeStack[3], calleeStack[4] =
										stack[a1], stack[a2], stack[a3], stack[a4]
								elseif np == 3 then
									calleeStack[1], calleeStack[2], calleeStack[3] = stack[a1], stack[a2], stack[a3]
								elseif np == 2 then
									calleeStack[1], calleeStack[2] = stack[a1], stack[a2]
								elseif np == 1 then
									calleeStack[1] = stack[a1]
								elseif np > 4 then
									calleeStack[1], calleeStack[2], calleeStack[3], calleeStack[4] =
										stack[a1], stack[a2], stack[a3], stack[a4]
									for i = 5, np do
										calleeStack[i] = nil
									end
								end
							end
							if nva > 0 then
								local vaBuf = ts.fVarargsBuf[nd]
								local va: { any }
								if vaBuf == nil or (ts.fVarargsCap[nd] or 0) < nva then
									local cap = if nva < 8 then 8 else nva
									va = table.create(cap)
									ts.fVarargsBuf[nd], ts.fVarargsCap[nd] = va, cap
								else
									va = vaBuf
								end
								local vStart = a1 + np
								if nva == 4 then
									va[1], va[2], va[3], va[4] =
										stack[vStart], stack[vStart + 1], stack[vStart + 2], stack[vStart + 3]
								elseif nva == 3 then
									va[1], va[2], va[3] = stack[vStart], stack[vStart + 1], stack[vStart + 2]
								elseif nva == 2 then
									va[1], va[2] = stack[vStart], stack[vStart + 1]
								elseif nva == 1 then
									va[1] = stack[vStart]
								end
								ts.fVarargs[nd], ts.fNvarargs[nd] = va, nva
							else
								ts.fVarargs[nd], ts.fNvarargs[nd] = EMPTY_VARARGS, 0
							end
							ts.depth, ts.activeStackSlots = nd, ts.activeStackSlots + frameSlots
							if nd > ts.maxDirtyDepth then
								ts.maxDirtyDepth = nd
							end
							ts.fStackSlots[nd], ts.fMeta[nd], ts.fClosure[nd], ts.fPc[nd], ts.fTop[nd] =
								frameSlots, calleeMeta, fn, 1, np + 1
							ts.curStack = calleeStack
							if d < 16 then
								return finishSubcall(ts, d, ctp.entry(calleeStack, ts))
							end
							ts.nextOp = ctp.entry
							return SWITCH
						end
						return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
					end
					local cachedFn: any = nil
					local cachedMeta: ClosureMeta? = nil
					local cachedCtp: CompiledProto? = nil
					local cachedEntry: Operation = nil :: any
					local cachedMaxStack = 0
					local cachedNp = 0
					local cachedNeedsZero = false
					local cachedIsSingleRet = false
					return function(stack: Stack, ts: ThreadState): any
						if hasLimits then
							local ic = ts.ic + blockCost
							if ic >= ts.thr then
								ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, callPc, ic, true)
								local m = ts.fMeta[ts.depth]
								if ctx.policyEpoch ~= compiledEpoch or m.env ~= env then
									return recompileAtPc(ctx, m, pc)
								end
							else
								ts.ic = ic
							end
						end
						if prefixOp ~= nil and not prefixOp(stack, ts) then
							return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
						end
						local fn = stack[a]
						local d = ts.depth
						if
							fn ~= nil
							and fn == cachedFn
							and cachedIsSingleRet
							and callArgs == cachedNp
							and not cachedNeedsZero
							and d < 16
							and ctx.policyEpoch == compiledEpoch
						then
							local nd = d + 1
							local calleeStack = ts.fStack[nd]
							local slotsAfter = ts.activeStackSlots + cachedMaxStack
							if
								calleeStack ~= nil
								and (cachedMaxStack <= 16 or (ts.fStackCap[nd] or 0) >= cachedMaxStack)
								and slotsAfter <= MAX_ACTIVE_STACK_SLOTS
							then
								local fRetCont, fMeta = ts.fRetCont, ts.fMeta
								ts.fPc[d], fRetCont[d] = callPc, DIRECT_CALL
								if callArgs == 1 then
									calleeStack[1] = stack[a1]
								elseif callArgs == 2 then
									calleeStack[1], calleeStack[2] = stack[a1], stack[a2]
								elseif callArgs == 3 then
									calleeStack[1], calleeStack[2], calleeStack[3] = stack[a1], stack[a2], stack[a3]
								elseif callArgs == 4 then
									calleeStack[1], calleeStack[2], calleeStack[3], calleeStack[4] =
										stack[a1], stack[a2], stack[a3], stack[a4]
								end
								ts.depth, ts.activeStackSlots = nd, slotsAfter
								if nd > ts.maxDirtyDepth then
									ts.maxDirtyDepth = nd
								end
								ts.fStackSlots[nd], fMeta[nd], ts.fClosure[nd] =
									cachedMaxStack, cachedMeta :: ClosureMeta, fn
								local resOp = cachedEntry(calleeStack, ts)
								if resOp == DIRECT_RET1 then
									fRetCont[d] = nil
									if nresults == 1 then
										stack[a] = ts.fastRetVal
									end
									local meta = fMeta[d]
									if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
										return recompileAtPc(ctx, meta, retPc)
									end
									return if chain then retCont(stack, ts) else retCont
								end
								ts.fRetPc[d], ts.fCallA[d], ts.fCallNRes[d], fRetCont[d] = retPc, a, nresults, retCont
								if resOp == SWITCH then
									return if ts.depth == d then ts.nextOp else SWITCH
								elseif resOp == nil then
									return nil
								end
								ts.curStack, ts.nextOp = calleeStack, resOp
								return SWITCH
							end
						end
						local calleeMeta: ClosureMeta?
						local ctp: CompiledProto?
						local curEpoch = ctx.policyEpoch
						if fn ~= nil and fn == cachedFn and curEpoch == compiledEpoch then
							calleeMeta = cachedMeta
							ctp = cachedCtp
						elseif fn == ts.fClosure[d] then
							local selfMeta = ts.fMeta[d]
							calleeMeta = selfMeta
							if compiledEpoch == curEpoch and selfMeta.env == env then
								ctp = selfCompiledRef[1]
							else
								ctp = getCompiledProto(ctx, selfMeta.proto, selfMeta.env)
								selfMeta.tproto = ctp
							end
						elseif fn ~= nil then
							calleeMeta = closureMeta[fn]
							if calleeMeta ~= nil and calleeMeta.ctx == ctx and calleeMeta.env == env then
								ctp = calleeMeta.tproto
								if ctp == nil or ctp.epoch ~= curEpoch or ctp.env ~= env then
									ctp = getCompiledProto(ctx, calleeMeta.proto, env)
									calleeMeta.tproto = ctp
								end
								local tp = ctp :: CompiledProto
								if calleeMeta.pdata == nil then
									calleeMeta.pdata = tp.pdata
								end
								if curEpoch == compiledEpoch then
									cachedFn, cachedMeta, cachedCtp = fn, calleeMeta, tp
									cachedEntry, cachedMaxStack, cachedNp, cachedNeedsZero, cachedIsSingleRet =
										tp.entry, tp.maxstacksize, tp.numparams, tp.needsZero, tp.isSingleRet
								end
							end
						end
						if calleeMeta ~= nil and ctp ~= nil then
							local selfMeta = ts.fMeta[d]
							local curRetCont = if curEpoch ~= compiledEpoch or selfMeta.env ~= env
								then recompileAtPc(ctx, selfMeta, retPc)
								else retCont
							return pushFastArgsAndSwitch(stack, ts, d, fn, calleeMeta, ctp, curRetCont)
						end
						if
							prefixOp == nil
							and not hasWriteLimits
							and not needsWrap
							and fn ~= nil
							and PURE_HOST_FNS[fn]
						then
							ts.fPc[d] = callPc
							local hfn: (...any) -> ...any = fn
							local res: any = if callArgs == 0
								then hfn()
								elseif callArgs == 1 then hfn(stack[a1])
								elseif callArgs == 2 then hfn(stack[a1], stack[a2])
								elseif callArgs == 3 then hfn(stack[a1], stack[a2], stack[a3])
								else hfn(stack[a1], stack[a2], stack[a3], stack[a4])
							if nresults == 1 then
								stack[a] = res
							end
							return retCont
						end
						return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
					end
				end
				-- General call op (handles debug hooks, callLimit, varargs > np, open args, arity > 3, multi-result)
				return function(stack: Stack, ts: ThreadState): any
					if hasLimits then
						local ic = ts.ic + blockCost
						if ic >= ts.thr then
							ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, callPc, ic, true)
						else
							ts.ic = ic
						end
					end
					if prefixOp ~= nil then
						prefixOp(stack, ts)
					end
					local fn = stack[a]
					if b > 0 and fn ~= nil then
						local d = ts.depth
						local calleeMeta = if fn == ts.fClosure[d] then ts.fMeta[d] else closureMeta[fn]
						if calleeMeta ~= nil and calleeMeta.ctx == ctx then
							return pushThreadedCallee(
								ts,
								d,
								stack,
								ctx,
								callPc,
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
					end
					return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
				end
			end

			if op == VOP_CALL then
				return makeInVmCall(nil)
			elseif op == VOP_GETIMPORT_CALL then
				local resolved = if ctx.safeenv then pdata.kVals[argD[pc]] else nil
				if resolved ~= nil then
					return makeInVmCall(function(stack: Stack): boolean
						stack[a] = resolved
						return true
					end)
				end
				return makeInVmCall(function(stack: Stack, ts: ThreadState): boolean
					local d = ts.depth
					local v, nic, nthr =
						getGuarded().execGuardedLookup(ts, d, pc, false, nil, nil, ts.ic + extraCost, bspArg, ts.thr)
					ts.ic, ts.thr = nic, nthr
					stack[a] = v
					return true
				end)
			elseif op == VOP_GETTABLEKS_CALL then
				local tb, k = argB[pc], auxVal[pc]
				return makeInVmCall(function(stack: Stack, ts: ThreadState): boolean
					local tbl = stack[tb]
					if type(tbl) == "table" and tbl ~= env then
						local val = rawget(tbl, k)
						if val ~= nil then
							if needsWrap and (type(val) == "function" or type(val) == "table") then
								val = wrapExtractedValue(val, wr)
							end
							stack[a] = val
							return true
						elseif getmetatable(tbl :: any) == nil then
							stack[a] = nil
							return true
						end
					end
					local d = ts.depth
					local val, nic, nthr =
						getGuarded().execGetTableSlow(ts, d, pc, tbl, k, ts.ic + extraCost, bspArg, ts.thr)
					ts.ic, ts.thr = nic, nthr
					stack[a] = val
					return true
				end)
			else -- VOP_NAMECALL_CALL
				local tb, methodName = argB[pc], auxVal[pc]
				local a1, a2 = a + 1, a + 2
				local blockStr = ctx.blockStringMethods
				if
					fastCallAllowed
					and (callArgs == 1 or callArgs == 2)
					and (nresults == 0 or nresults == 1)
					and not needsWrap
				then
					local isTwoArgs = callArgs == 2
					local pureStrFn: ((...any) -> ...any)? = nil
					if not blockStr and not hasWriteLimits then
						local cand = (string :: any)[methodName]
						if cand ~= nil and PURE_HOST_FNS[cand] then
							pureStrFn = cand
						end
					end
					local cachedFn: any = nil
					local cachedMeta: ClosureMeta? = nil
					local cachedEntry: Operation = nil :: any
					local cachedMaxStack = 0
					local cachedNp = 0
					local cachedNeedsZero = false
					local cachedIsSingleRet = false
					return function(stack: Stack, ts: ThreadState): any
						if hasLimits then
							local ic = ts.ic + blockCost
							if ic >= ts.thr then
								ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, callPc, ic, true)
							else
								ts.ic = ic
							end
						end
						local obj = stack[tb]
						local ot = type(obj)
						local resolved: any = nil
						if ot == "table" and obj ~= env then
							resolved = rawget(obj, methodName)
							if resolved == nil then
								local mt = resolveLiveMetatable(obj)
								local idx = if mt ~= nil then rawget(mt, "__index") else nil
								resolved = if type(idx) == "table"
									then rawget(idx :: { [any]: unknown }, methodName)
									else nil
							end
						elseif ot == "string" then
							if pureStrFn ~= nil then
								local pfn: (...any) -> ...any = pureStrFn :: any
								ts.fPc[ts.depth] = callPc
								if nresults == 1 then
									stack[a] = if isTwoArgs then pfn(obj, stack[a2]) else pfn(obj)
								elseif isTwoArgs then
									pfn(obj, stack[a2])
								else
									pfn(obj)
								end
								return if chain then retCont(stack, ts) else retCont
							elseif not blockStr then
								resolved = (string :: any)[methodName]
							end
						end
						-- Monomorphic inline cache fast path for same-context Luau methods
						if resolved ~= nil and resolved == cachedFn and ctx.policyEpoch == compiledEpoch then
							local d = ts.depth
							local fMeta = ts.fMeta
							if fMeta[d].env == env then
								local nd = d + 1
								if
									cachedIsSingleRet
									and callArgs == cachedNp
									and not cachedNeedsZero
									and d < 16
									and ts.activeStackSlots + cachedMaxStack <= MAX_ACTIVE_STACK_SLOTS
								then
									local calleeStack = ts.fStack[nd]
									if
										calleeStack ~= nil
										and (cachedMaxStack <= 16 or (ts.fStackCap[nd] or 0) >= cachedMaxStack)
									then
										local fRetCont = ts.fRetCont
										ts.fPc[d], fRetCont[d] = callPc, DIRECT_CALL
										if isTwoArgs then
											calleeStack[1], calleeStack[2] = obj, stack[a2]
										else
											calleeStack[1] = obj
										end
										ts.depth, ts.activeStackSlots = nd, ts.activeStackSlots + cachedMaxStack
										if nd > ts.maxDirtyDepth then
											ts.maxDirtyDepth = nd
										end
										ts.fStackSlots[nd], fMeta[nd], ts.fClosure[nd] =
											cachedMaxStack, cachedMeta :: ClosureMeta, resolved
										local resOp = cachedEntry(calleeStack, ts)
										if resOp == DIRECT_RET1 then
											fRetCont[d] = nil
											if nresults == 1 then
												stack[a] = ts.fastRetVal
											end
											local meta = fMeta[d]
											if ctx.policyEpoch ~= compiledEpoch or meta.env ~= env then
												return recompileAtPc(ctx, meta, retPc)
											end
											return if chain then retCont(stack, ts) else retCont
										end
										ts.fRetPc[d], ts.fCallA[d], ts.fCallNRes[d], fRetCont[d] =
											retPc, a, nresults, retCont
										if resOp == SWITCH then
											return if ts.depth == d then ts.nextOp else SWITCH
										elseif resOp == nil then
											return nil
										end
										ts.curStack, ts.nextOp = calleeStack, resOp
										return SWITCH
									end
								end
								if
									nd < 20000 + ts.callLimitHeadroom
									and ts.activeStackSlots + cachedMaxStack <= MAX_ACTIVE_STACK_SLOTS
								then
									ts.fPc[d], ts.fRetPc[d], ts.fCallA[d], ts.fCallNRes[d], ts.fRetCont[d] =
										callPc, retPc, a, nresults, retCont
									local calleeStack = ts.fStack[nd]
									if calleeStack == nil or (ts.fStackCap[nd] or 0) < cachedMaxStack then
										calleeStack = allocCalleeStack(ts, nd, cachedMaxStack)
									else
										ts.fIsCFrame[nd], ts.fIsPcall[nd] = false, false
										if cachedNeedsZero then
											table.clear(calleeStack)
										end
									end
									if isTwoArgs then
										if cachedNp == 2 then
											calleeStack[1], calleeStack[2] = obj, stack[a2]
										elseif cachedNp == 1 then
											calleeStack[1] = obj
										elseif cachedNp > 2 then
											calleeStack[1], calleeStack[2] = obj, stack[a2]
											for i = 3, cachedNp do
												calleeStack[i] = nil
											end
										end
									else
										if cachedNp >= 1 then
											calleeStack[1] = obj
											for i = 2, cachedNp do
												calleeStack[i] = nil
											end
										end
									end
									ts.depth, ts.activeStackSlots = nd, ts.activeStackSlots + cachedMaxStack
									if nd > ts.maxDirtyDepth then
										ts.maxDirtyDepth = nd
									end
									ts.fStackSlots[nd], fMeta[nd], ts.fClosure[nd], ts.fPc[nd], ts.fTop[nd] =
										cachedMaxStack, cachedMeta :: ClosureMeta, resolved, 1, cachedNp + 1
									ts.curStack = calleeStack
									if d < 16 then
										return finishSubcall(ts, d, cachedEntry(calleeStack, ts))
									end
									ts.nextOp = cachedEntry
									return SWITCH
								end
							end
						end
						stack[a1] = obj
						if resolved == nil then
							local d = ts.depth
							local v, nic, nthr = getGuarded().execGuardedLookup(
								ts,
								d,
								pc,
								true,
								obj,
								methodName,
								ts.ic + extraCost,
								bspArg,
								ts.thr
							)
							ts.ic, ts.thr = nic, nthr
							resolved = v
						elseif
							HOST_WRAPPERS[resolved] ~= nil
							and (type(resolved) == "function" or type(resolved) == "table")
						then
							resolved = wrapExtractedValue(resolved, wr)
						elseif type(resolved) == "userdata" and typeofFn(resolved) == "Instance" then
							resolved = resolveShadowedInstanceMethod(obj, methodName, resolved)
						end
						stack[a] = resolved
						local calleeMeta = if resolved ~= nil then closureMeta[resolved] else nil
						if calleeMeta ~= nil and calleeMeta.ctx == ctx and calleeMeta.env == env then
							local curEpoch = ctx.policyEpoch
							local ctp: CompiledProto? = calleeMeta.tproto
							if ctp == nil or ctp.epoch ~= curEpoch or ctp.env ~= env then
								ctp = getCompiledProto(ctx, calleeMeta.proto, env)
								calleeMeta.tproto = ctp
							end
							local tp = ctp :: CompiledProto
							if calleeMeta.pdata == nil then
								calleeMeta.pdata = tp.pdata
							end
							if not tp.isvararg or callArgs <= tp.numparams then
								if curEpoch == compiledEpoch then
									cachedFn, cachedMeta = resolved, calleeMeta
									cachedEntry, cachedMaxStack, cachedNp, cachedNeedsZero, cachedIsSingleRet =
										tp.entry, tp.maxstacksize, tp.numparams, tp.needsZero, tp.isSingleRet
								end
								local d = ts.depth
								local nd = d + 1
								local maxstack = tp.maxstacksize
								if
									nd < 20000 + ts.callLimitHeadroom
									and ts.activeStackSlots + maxstack <= MAX_ACTIVE_STACK_SLOTS
								then
									local selfMeta = ts.fMeta[d]
									local curRetCont = if curEpoch ~= compiledEpoch or selfMeta.env ~= env
										then recompileAtPc(ctx, selfMeta, retPc)
										else retCont
									ts.fPc[d], ts.fRetPc[d], ts.fCallA[d], ts.fCallNRes[d], ts.fRetCont[d] =
										callPc, retPc, a, nresults, curRetCont
									local calleeStack = ts.fStack[nd]
									if calleeStack == nil or (ts.fStackCap[nd] or 0) < maxstack then
										calleeStack = allocCalleeStack(ts, nd, maxstack)
									else
										ts.fIsCFrame[nd], ts.fIsPcall[nd] = false, false
										if tp.needsZero then
											table.clear(calleeStack)
										end
									end
									local np = tp.numparams
									if isTwoArgs then
										if np == 2 then
											calleeStack[1], calleeStack[2] = obj, stack[a2]
										elseif np == 1 then
											calleeStack[1] = obj
										elseif np > 2 then
											calleeStack[1], calleeStack[2] = obj, stack[a2]
											for i = 3, np do
												calleeStack[i] = nil
											end
										end
									else -- callArgs == 1
										if np >= 1 then
											calleeStack[1] = obj
											for i = 2, np do
												calleeStack[i] = nil
											end
										end
									end
									ts.depth, ts.activeStackSlots = nd, ts.activeStackSlots + maxstack
									if nd > ts.maxDirtyDepth then
										ts.maxDirtyDepth = nd
									end
									ts.fStackSlots[nd], ts.fMeta[nd], ts.fClosure[nd], ts.fPc[nd], ts.fTop[nd] =
										maxstack, calleeMeta, resolved, 1, np + 1
									ts.fVarargs[nd], ts.fNvarargs[nd] = EMPTY_VARARGS, 0
									ts.curStack, ts.nextOp = calleeStack, tp.entry
									return SWITCH
								end
							end
						end
						if not hasWriteLimits and resolved ~= nil and PURE_HOST_FNS[resolved] then
							ts.fPc[ts.depth] = callPc
							local hfn: (...any) -> ...any = resolved
							if nresults == 1 then
								stack[a] = if isTwoArgs then hfn(obj, stack[a2]) else hfn(obj)
							else
								if isTwoArgs then
									hfn(obj, stack[a2])
								else
									hfn(obj)
								end
							end
							return retCont
						end
						return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
					end
				end
				return makeInVmCall(function(stack: Stack, ts: ThreadState): boolean
					local obj = stack[tb]
					stack[a1] = obj
					local resolved: any = nil
					local ot = type(obj)
					if ot == "table" and obj ~= env then
						resolved = rawget(obj, methodName)
						if resolved == nil then
							local mt = resolveLiveMetatable(obj)
							local idx = if mt ~= nil then rawget(mt, "__index") else nil
							resolved = if type(idx) == "table"
								then rawget(idx :: { [any]: unknown }, methodName)
								else nil
						end
					elseif ot == "string" and not blockStr then
						resolved = (string :: any)[methodName]
					end
					if resolved ~= nil then
						if
							(needsWrap or HOST_WRAPPERS[resolved] ~= nil)
							and (type(resolved) == "function" or type(resolved) == "table")
						then
							resolved = wrapExtractedValue(resolved, wr)
						elseif type(resolved) == "userdata" and typeofFn(resolved) == "Instance" then
							resolved = resolveShadowedInstanceMethod(obj, methodName, resolved)
						end
						stack[a] = resolved
						return true
					end
					local d = ts.depth
					local v, nic, nthr = getGuarded().execGuardedLookup(
						ts,
						d,
						pc,
						true,
						obj,
						methodName,
						ts.ic + extraCost,
						bspArg,
						ts.thr
					)
					ts.ic, ts.thr = nic, nthr
					stack[a] = v
					return true
				end)
			end
		elseif op == VOP_RETURN then
			local retB = argB[pc]
			local hasOpenTop = pdata.hasOpenTop
			local isVarargProto = proto.isvararg
			local protoMaxStack = proto.maxstacksize
			local alwaysClearOnRet = hasOpenTop or protoMaxStack > 16
			if not ctx.hasDebugHooks and ctx.callLimit == nil then
				if retB == 2 then -- Fast 1-result return (fib, closures, getters, pcall!)
					return function(stack: Stack, ts: ThreadState): any
						if hasLimits then
							local ic = ts.ic + blockCost
							if ic >= ts.thr then
								ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, false)
							else
								ts.ic = ic
							end
						end
						local d = ts.depth
						if isSingleRetProto then
							local callerDepth = d - 1
							if d > ts.entryDepth + 1 and ts.fRetCont[callerDepth] == DIRECT_CALL then
								ts.fastRetVal = stack[a]
								if alwaysClearOnRet then
									table.clear(stack)
								end
								ts.activeStackSlots -= protoMaxStack
								ts.fMeta[d], ts.fClosure[d] = nil :: any, nil
								ts.depth = callerDepth
								return DIRECT_RET1
							end
						elseif ts.fHasOpenUv[d] then
							closeUpvals(ts, d, 1)
						end
						if d > ts.entryDepth + 1 then
							local callerDepth = d - 1
							local isCFrame = ts.fIsCFrame[callerDepth]
							if not isCFrame then
								local cm = ts.fMeta[callerDepth]
								if cm.ctx == ctx then
									local callerStack = ts.fStack[callerDepth]
									local ca, cn = ts.fCallA[callerDepth], ts.fCallNRes[callerDepth]
									local r1 = stack[a]
									if cn == 1 then
										callerStack[ca] = r1
									elseif cn < 0 then
										callerStack[ca], ts.fTop[callerDepth] = r1, ca + 1
									elseif cn > 1 then
										callerStack[ca] = r1
										for i = 1, cn - 1 do
											callerStack[ca + i] = nil
										end
									end
									if alwaysClearOnRet then
										table.clear(stack)
									end
									if isVarargProto then
										ts.activeStackSlots -= ts.fStackSlots[d]
										if ts.fNvarargs[d] > 0 then
											clearFrameVarargs(ts, d)
										end
									else
										ts.activeStackSlots -= protoMaxStack
									end
									ts.fStackSlots[d], ts.fMeta[d], ts.fClosure[d], ts.fRetCont[d] =
										0, nil :: any, nil, nil
									ts.depth, ts.curStack = callerDepth, callerStack
									if ctx.policyEpoch == compiledEpoch and cm.env == env then
										ts.nextOp = ts.fRetCont[callerDepth]
									else
										local ctp = cm.tproto :: CompiledProto?
										if ctp ~= nil and ctp.epoch == ctx.policyEpoch and ctp.env == cm.env then
											ts.nextOp = ts.fRetCont[callerDepth]
										else
											ctp = getCompiledProto(ctx, cm.proto, cm.env)
											cm.tproto = ctp
											ts.nextOp = (ctp :: CompiledProto).opsByPc[ts.fRetPc[callerDepth]]
										end
									end
									return SWITCH
								end
							elseif ts.fIsPcall[callerDepth] then
								local dstD = callerDepth - 1
								local cm = ts.fMeta[dstD]
								if cm.ctx == ctx then
									local callerStack = ts.fStack[dstD]
									local ca, cn = ts.fCallA[dstD], ts.fCallNRes[dstD]
									local r1 = stack[a]
									if cn == 2 then
										callerStack[ca], callerStack[ca + 1] = true, r1
									elseif cn == 1 then
										callerStack[ca] = true
									elseif cn < 0 then
										callerStack[ca], callerStack[ca + 1], ts.fTop[dstD] = true, r1, ca + 2
									elseif cn > 2 then
										callerStack[ca], callerStack[ca + 1] = true, r1
										for i = 2, cn - 1 do
											callerStack[ca + i] = nil
										end
									end
									local slots = ts.fStackSlots[d]
									if hasOpenTop or slots > 16 then
										table.clear(stack)
									end
									ts.activeStackSlots -= slots
									ts.fStackSlots[d], ts.fMeta[d], ts.fClosure[d], ts.fRetCont[d] =
										0, nil :: any, nil, nil
									if ts.fNvarargs[d] > 0 then
										clearFrameVarargs(ts, d)
									end
									ts.pcallDepth = ts.fSavedPcallDepth[callerDepth] or 0
									local savedXp = ts.fSavedXpcallDepth[callerDepth]
									if savedXp ~= nil then
										ts.xpcallCaptureDepth = savedXp
										ts.xpcallSnapshot = ts.fSavedXpcallSnap[callerDepth]
										ts.xpcallSnapshotInsertDepth = ts.fSavedXpcallIns[callerDepth] or 0
									end
									ts.fIsCFrame[callerDepth], ts.fIsPcall[callerDepth], ts.fCFunc[callerDepth], ts.fCName[callerDepth], ts.fSavedPcallDepth[callerDepth] =
										false, false, nil, nil, nil
									ts.fSavedXpcallDepth[callerDepth], ts.fSavedXpcallSnap[callerDepth], ts.fSavedXpcallIns[callerDepth] =
										nil, nil, nil
									ts.depth, ts.curStack = dstD, callerStack
									local ctp = cm.tproto :: CompiledProto?
									if ctp ~= nil and ctp.epoch == ctx.policyEpoch and ctp.env == cm.env then
										ts.nextOp = ts.fRetCont[dstD]
									else
										ctp = getCompiledProto(ctx, cm.proto, cm.env)
										cm.tproto = ctp
										ts.nextOp = (ctp :: CompiledProto).opsByPc[ts.fRetPc[dstD]]
									end
									return SWITCH
								end
							end
						end
						return execReturnGeneral(ts, stack, pc, a, 2)
					end
				elseif retB == 1 then -- Fast 0-result return (quicksort, void helpers)
					return function(stack: Stack, ts: ThreadState): any
						if hasLimits then
							local ic = ts.ic + blockCost
							if ic >= ts.thr then
								ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, false)
							else
								ts.ic = ic
							end
						end
						local d = ts.depth
						if ts.fHasOpenUv[d] then
							closeUpvals(ts, d, 1)
						end
						if d > ts.entryDepth + 1 then
							local callerDepth = d - 1
							if not ts.fIsCFrame[callerDepth] then
								local cm = ts.fMeta[callerDepth]
								if cm.ctx == ctx then
									local callerStack = ts.fStack[callerDepth]
									local ca, cn = ts.fCallA[callerDepth], ts.fCallNRes[callerDepth]
									if cn < 0 then
										ts.fTop[callerDepth] = ca
									else
										for i = 0, cn - 1 do
											callerStack[ca + i] = nil
										end
									end
									local slots = ts.fStackSlots[d]
									if hasOpenTop or slots > 16 then
										table.clear(stack)
									end
									ts.activeStackSlots -= slots
									ts.fStackSlots[d], ts.fMeta[d], ts.fClosure[d], ts.fRetCont[d] =
										0, nil :: any, nil, nil
									if ts.fNvarargs[d] > 0 then
										clearFrameVarargs(ts, d)
									end
									ts.depth, ts.curStack = callerDepth, callerStack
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
						return execReturnGeneral(ts, stack, pc, a, 1)
					end
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				if hasLimits then
					local ic = ts.ic + blockCost
					if ic >= ts.thr then
						ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, false)
					else
						ts.ic = ic
					end
				end
				return execReturnGeneral(ts, stack, pc, a, retB)
			end
		elseif op == VOP_FASTPCALL then
			if a == 0 and bit32.btest(ctx.safeRootsMask, RuntimeEnv.ROOT_BIT_PCALL) then
				local ra, callB, callNresults, afterCallPc = auxVal[pc], argB[pc], argC[pc], argD[pc]
				local afterCont: Operation = nil :: any
				bindTarget(afterCallPc, function(f: Operation)
					afterCont = f
				end)
				local fastPcallAllowed = callB >= 2 and callB <= 4 and not ctx.hasDebugHooks and ctx.callLimit == nil
				local argCount = callB - 2
				local ra1, ra2, ra3 = ra + 1, ra + 2, ra + 3
				return function(stack: Stack, ts: ThreadState): any
					local d = ts.depth
					local callArgs = if callB == 0 then (ts.fTop[d] - ra1) else (callB - 1)
					local rawFn = if callArgs >= 1 then stack[ra1] else nil
					local argFn = if needsWrap and rawFn ~= nil then wrapExtractedValue(rawFn, wr) else rawFn
					local argMeta = if type(argFn) == "function" then closureMeta[argFn] else nil
					if argMeta ~= nil then
						if hasLimits then
							local ic = ts.ic + blockCost
							if ic >= ts.thr then
								ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, d, pc, ic, true)
								local m = ts.fMeta[d]
								if ctx.policyEpoch ~= compiledEpoch or m.env ~= env then
									return recompileAtPc(ctx, m, pc)
								end
							else
								ts.ic = ic
							end
						end
						if fastPcallAllowed and argMeta.ctx == ctx and argMeta.env == env then
							local ctp: CompiledProto? = argMeta.tproto
							if ctp == nil or ctp.epoch ~= compiledEpoch then
								ctp = getCompiledProto(ctx, argMeta.proto, env)
								argMeta.tproto = ctp
							end
							local tp = ctp :: CompiledProto
							if argMeta.pdata == nil then
								argMeta.pdata = tp.pdata
							end
							if not tp.isvararg or argCount <= tp.numparams then
								local pd = d + 1
								local nd = pd + 1
								local maxstack = tp.maxstacksize
								if
									nd < 20000 + ts.callLimitHeadroom
									and ts.activeStackSlots + maxstack <= MAX_ACTIVE_STACK_SLOTS
								then
									ts.fPc[d], ts.fRetPc[d], ts.fCallA[d], ts.fCallNRes[d], ts.fRetCont[d] =
										pc, afterCallPc, ra, callNresults, afterCont
									ts.fIsCFrame[pd], ts.fCFunc[pd], ts.fCName[pd], ts.fIsPcall[pd] =
										true, hostPcall, "pcall", true
									ts.fSavedPcallDepth[pd], ts.pcallDepth = ts.pcallDepth, pd
									ts.fCallA[pd], ts.fCallNRes[pd], ts.fRetPc[pd] = ra, callNresults, afterCallPc
									if ts.xpcallCaptureDepth > 0 or ts.xpcallSnapshot ~= nil then
										ts.fSavedXpcallDepth[pd], ts.fSavedXpcallSnap[pd], ts.fSavedXpcallIns[pd] =
											ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth
										ts.xpcallCaptureDepth, ts.xpcallSnapshot, ts.xpcallSnapshotInsertDepth =
											0, nil, 0
									end
									local calleeStack = ts.fStack[nd]
									if calleeStack == nil or (ts.fStackCap[nd] or 0) < maxstack then
										calleeStack = allocCalleeStack(ts, nd, maxstack)
									else
										ts.fIsCFrame[nd], ts.fIsPcall[nd] = false, false
										if tp.needsZero then
											table.clear(calleeStack)
										end
									end
									local np = tp.numparams
									if argCount == 0 then
										for i = 1, np do
											calleeStack[i] = nil
										end
									elseif argCount == 1 then
										if np >= 1 then
											calleeStack[1] = stack[ra2]
											for i = 2, np do
												calleeStack[i] = nil
											end
										end
									else -- argCount == 2
										if np >= 2 then
											calleeStack[1], calleeStack[2] = stack[ra2], stack[ra3]
											for i = 3, np do
												calleeStack[i] = nil
											end
										elseif np == 1 then
											calleeStack[1] = stack[ra2]
										end
									end
									ts.depth, ts.activeStackSlots = nd, ts.activeStackSlots + maxstack
									if nd > ts.maxDirtyDepth then
										ts.maxDirtyDepth = nd
									end
									ts.fStackSlots[nd], ts.fMeta[nd], ts.fClosure[nd], ts.fPc[nd], ts.fTop[nd] =
										maxstack, argMeta, argFn, 1, np + 1
									ts.fVarargs[nd], ts.fNvarargs[nd] = EMPTY_VARARGS, 0
									ts.curStack, ts.nextOp = calleeStack, tp.entry
									return SWITCH
								end
							end
						end
						return pushThreadedCallee(
							ts,
							d,
							stack,
							ctx,
							pc,
							afterCallPc,
							afterCont,
							ra,
							callNresults,
							ra2,
							callArgs - 1,
							argFn,
							argMeta,
							true
						)
					end
					return cont
				end
			end
			return cont
		elseif op == VOP_COVERAGE then
			local covMap = ctx.coverage
			if covMap == nil then
				covMap = {}
				ctx.coverage = covMap
			end
			local pid = proto.id + 1
			local protoCov: { number } = (covMap :: { [number]: { number } })[pid] or {}
			(covMap :: { [number]: { number } })[pid] = protoCov
			return function(stack: Stack, ts: ThreadState): any
				local hits = protoCov[pc] or 0
				if hits < 0x7fffff then
					protoCov[pc] = hits + 1
				end
				return if chain then cont(stack, ts) else cont
			end
		else
			return getCold().lowerColdVop(
				coldHooks,
				ctx,
				proto,
				pdata,
				env,
				upvalMutable,
				opsByPc,
				pc,
				nextPc,
				compiledEpoch,
				blockCost,
				cont,
				bindTarget,
				bindExact
			)
		end
	end

	-- Build basic-block fusion & host-loop overrides on top of exact single-op closures.
	local function compileProtoInternal(ctx: ModuleContext, proto: Proto, env: { [any]: any }): CompiledProto
		local pdata = getPredecoded(ctx, proto)
		local pcode, clen = proto.code, #proto.code
		local ops, argC, argD = pdata.ops, pdata.argC, pdata.argD
		local protos = ctx.protos
		local mutMap = computeModuleUpvalMutability(ctx)
		local upvalMutable = mutMap[proto.id + 1]
		local compiledEpoch = ctx.policyEpoch

		-- 1. Walk instruction layout and record jump targets + loop presence
		local insnPcs: { number } = {}
		local nextPcMap: { [number]: number } = {}
		local jumpTargets: { [number]: boolean } = {}
		local ci = 1
		while ci <= clen do
			insnPcs[#insnPcs + 1] = ci
			local op = ops[ci]
			local step = vopStep(pdata, proto, protos, ci)
			nextPcMap[ci] = ci + step
			-- Mark branch targets
			if
				op == VOP_JUMP
				or op == VOP_JUMPBACK
				or op == VOP_JUMPX
				or op == VOP_JUMPIF
				or op == VOP_JUMPIFNOT
				or (op >= VOP_JUMPIFLT and op <= VOP_JUMPIFNOTLT)
				or (op >= VOP_JUMPXEQKNIL and op <= VOP_JUMPXEQKS)
				or op == VOP_FORNPREP
				or op == VOP_FORNLOOP
				or op == VOP_FORNLOOP_SLOW
				or op == VOP_FORGLOOP
				or op == VOP_FORGPREP
				or op == VOP_FORGPREP_INEXT
				or op == VOP_FORGPREP_NEXT
				or op == VOP_CMPPROTO
				or op == VOP_LOADN_JUMPIFCMP
				or op == VOP_ADDK_FORNLOOP
				or op == VOP_ADD_FORNLOOP
				or op == VOP_ADDK_JUMPBACK
				or op == VOP_GETTABLE_JUMPIFCMP
			then
				local t = argD[ci]
				if t ~= nil and t >= 1 and t <= clen then
					jumpTargets[t] = true
				end
			elseif op == VOP_LOADB then
				local t = argC[ci]
				if t ~= nil and t ~= ci + 1 then
					jumpTargets[t] = true
				end
			end
			ci += step
		end

		local opsByPc: { [number]: Operation } = {}
		local pending: { [number]: { (Operation) -> () } } = {}
		local refsByPc: { [number]: { (Operation) -> () } } = {}
		local aliasOf: { [number]: number } = {}
		local selfCompiledRef: { CompiledProto? } = { nil }
		local isGuarded = ctx.isGuarded
		local hasLimits = ctx.hasLimits

		-- 1b. Transparent alias map (bypass NOP, PREPVARARGS, unguarded JUMP/JUMPBACK with 0 hops!)
		for _, pc in insnPcs do
			local op = ops[pc]
			if op == VOP_NOP or op == VOP_PREPVARARGS then
				local nxt = nextPcMap[pc]
				if nxt <= clen and nxt ~= pc then
					aliasOf[pc] = nxt
				end
			elseif op == VOP_JUMP then
				local target = argD[pc]
				if target ~= pc and not (hasLimits and target <= pc) then
					aliasOf[pc] = target
				end
			elseif op == VOP_JUMPBACK then
				local target = argD[pc]
				if target ~= pc and not hasLimits then
					aliasOf[pc] = target
				end
			end
		end

		local function resolveAlias(tpc: number): number
			local cur = tpc
			for _ = 1, 16 do
				local nxt = aliasOf[cur]
				if nxt == nil then
					break
				end
				cur = nxt
			end
			return cur
		end

		local blockCosts: { [number]: number } = {}
		if hasLimits then
			local runCost = 0
			for _, pc in insnPcs do
				if jumpTargets[pc] then
					runCost = 0
				end
				local op = ops[pc]
				local stepCost = if op == VOP_NAMECALL_CALL
						or op == VOP_GETTABLEKS_CALL
						or op == VOP_GETIMPORT_CALL
						or op == VOP_LOADN_JUMPIFCMP
						or op == VOP_ADDK_FORNLOOP
						or op == VOP_ADD_FORNLOOP
						or op == VOP_AFFINE_K
						or op == VOP_ADDK_JUMPBACK
						or op == VOP_GETTABLE_JUMPIFCMP
					then 2
					else 1
				runCost += stepCost
				blockCosts[pc] = runCost
				if
					op == VOP_CALL
					or op == VOP_NAMECALL_CALL
					or op == VOP_GETTABLEKS_CALL
					or op == VOP_GETIMPORT_CALL
					or op == VOP_RETURN
					or op == VOP_JUMP
					or op == VOP_JUMPBACK
					or op == VOP_JUMPX
					or op == VOP_FORNLOOP
					or op == VOP_FORNLOOP_SLOW
					or op == VOP_FORGLOOP
					or op == VOP_CMPPROTO
					or op == VOP_ADDK_FORNLOOP
					or op == VOP_ADD_FORNLOOP
					or op == VOP_ADDK_JUMPBACK
					or op == VOP_FASTPCALL
					or ((op == VOP_FORGPREP_INEXT or op == VOP_FORGPREP_NEXT) and argD[pc] <= pc)
				then
					runCost = 0
				end
			end
		end

		-- Classify pure single-result non-calling leaf protos for direct call fast return.
		local isSingleRetProto = not proto.isvararg
			and not pdata.hasOpenTop
			and not ctx.hasDebugHooks
			and ctx.callLimit == nil
		if isSingleRetProto then
			for _, pc in insnPcs do
				local op = ops[pc]
				if
					op == VOP_CALL
					or op == VOP_NAMECALL_CALL
					or op == VOP_GETTABLEKS_CALL
					or op == VOP_GETIMPORT_CALL
					or op == VOP_FASTPCALL
					or op == VOP_FORGPREP
					or op == VOP_FORGPREP_INEXT
					or op == VOP_FORGPREP_NEXT
					or op == VOP_FORGLOOP
					or op == VOP_NEWCLOSURE
					or op == VOP_DUPCLOSURE
					or op == VOP_CLOSEUPVALS
					or (op == VOP_RETURN and pdata.argB[pc] ~= 2)
				then
					isSingleRetProto = false
					break
				end
			end
		end

		-- 2. Lower every single instruction bottom-up so forward continuations resolve directly!
		-- Compute bounded strictly-forward intra-block chaining depth (max 12 frames) so straight-line
		-- ops run via direct tail calls without bouncing through runThreadedLoop on every instruction.
		local chainDepth: { [number]: number } = {}
		for idx = #insnPcs, 1, -1 do
			local pc = insnPcs[idx]
			local nxt = nextPcMap[pc]
			local op = ops[pc]
			local canChain = false
			if
				nxt <= clen
				and (
					op == VOP_MOVE
					or op == VOP_LOADN
					or op == VOP_LOADK
					or op == VOP_LOADNIL
					or op == VOP_GETUPVAL
					or op == VOP_SETUPVAL
					or op == VOP_ADDK
					or op == VOP_SUBK
					or op == VOP_MULK
					or op == VOP_MODK
					or op == VOP_DIVK
					or op == VOP_POWK
					or op == VOP_IDIVK
					or op == VOP_ADD
					or op == VOP_SUB
					or op == VOP_MUL
					or op == VOP_MOD
					or op == VOP_DIV
					or op == VOP_POW
					or op == VOP_IDIV
					or op == VOP_GETTABLEKS
					or op == VOP_SETTABLEKS
					or op == VOP_GETTABLE
					or op == VOP_GETTABLEN
					or op == VOP_SETTABLE
					or op == VOP_SETTABLEN
					or op == VOP_GETIMPORT
					or op == VOP_CALL
					or op == VOP_NAMECALL_CALL
				)
			then
				local rt = resolveAlias(nxt)
				if rt > pc then
					local nd = (chainDepth[rt] or 0) + 1
					if nd <= 12 then
						canChain = true
						chainDepth[pc] = nd
					end
				end
			end
			local compiledOp = lowerSingleVop(
				ctx,
				proto,
				pdata,
				env,
				upvalMutable,
				opsByPc,
				pending,
				refsByPc,
				resolveAlias,
				pc,
				nxt,
				compiledEpoch,
				selfCompiledRef,
				blockCosts[pc] or 1,
				canChain,
				isSingleRetProto
			)
			opsByPc[pc] = compiledOp
			local setters = pending[pc]
			if setters ~= nil then
				for _, setter in setters do
					setter(compiledOp)
				end
				pending[pc] = nil
			end
		end

		-- 2b. Resolve any remaining pending targets (e.g., pc + 1 second half of a fused Verifier VOP on slow bailout!)
		while true do
			local remPc: number? = nil
			for tpc in pending do
				remPc = tpc
				break
			end
			if remPc == nil then
				break
			end
			local tpc = remPc :: number
			local setters = pending[tpc]
			pending[tpc] = nil
			local targetOp = opsByPc[tpc]
			if targetOp == nil then
				local rawOp = bit32.band(pcode[tpc], 0xff)
				local tStep = OP_LENGTHS[rawOp] or 1
				targetOp = lowerSingleVop(
					ctx,
					proto,
					pdata,
					env,
					upvalMutable,
					opsByPc,
					pending,
					refsByPc,
					resolveAlias,
					tpc,
					tpc + tStep,
					compiledEpoch,
					selfCompiledRef,
					1,
					false,
					false
				)
				opsByPc[tpc] = targetOp
			end
			for _, setter in setters do
				setter(targetOp)
			end
		end

		-- Build effectiveOps (alias-resolved entry table) while keeping opsByPc strictly pure for OSR bailouts!
		local effectiveOps: { [number]: Operation } = {}
		for _, pc in insnPcs do
			effectiveOps[pc] = opsByPc[resolveAlias(pc)]
		end

		local function bindEffective(tpc: number, setter: (Operation) -> ())
			local rt = resolveAlias(tpc)
			local rlist = refsByPc[rt]
			if rlist == nil then
				refsByPc[rt] = { setter }
			else
				rlist[#rlist + 1] = setter
			end
			local existing = effectiveOps[rt] or opsByPc[rt]
			if existing ~= nil then
				setter(existing)
			end
		end

		local function applyOverride(pc: number, newOp: Operation)
			effectiveOps[pc] = newOp
			local setters = refsByPc[pc]
			if setters ~= nil then
				for _, setter in setters do
					setter(newOp)
				end
			end
		end

		-- 3. Uniform basic-block 2-op pair fusion for Tier-2 frames without debug/line hooks.
		if not ctx.hasLineHook and not ctx.hasDebugHooks and #insnPcs >= 4 then
			local fOps, fArgA, fArgB, fArgC, fArgD, fAuxVal =
				pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
			local nInsns = #insnPcs
			local idx = 1
			while idx <= nInsns - 1 do
				local pc1, pc2 = insnPcs[idx], insnPcs[idx + 1]
				if not jumpTargets[pc2] and effectiveOps[pc1] == opsByPc[resolveAlias(pc1)] then
					local op1, op2 = fOps[pc1], fOps[pc2]
					if
						(op1 == VOP_MOVE or op1 == VOP_LOADN or op1 == VOP_LOADK or op1 == VOP_LOADNIL)
						and (op2 == VOP_MOVE or op2 == VOP_LOADN or op2 == VOP_LOADK or op2 == VOP_LOADNIL)
					then
						local a1, b1, d1, k1 = fArgA[pc1], fArgB[pc1], fArgD[pc1], fAuxVal[pc1]
						local a2, b2, d2, k2 = fArgA[pc2], fArgB[pc2], fArgD[pc2], fAuxVal[pc2]
						local afterCont: Operation = nil :: any
						bindEffective(nextPcMap[pc2], function(f: Operation)
							afterCont = f
						end)
						applyOverride(pc1, function(stack: Stack): any
							if op1 == VOP_MOVE then
								stack[a1] = stack[b1]
							elseif op1 == VOP_LOADN then
								stack[a1] = d1
							elseif op1 == VOP_LOADK then
								stack[a1] = k1
							else
								stack[a1] = nil
							end
							if op2 == VOP_MOVE then
								stack[a2] = stack[b2]
							elseif op2 == VOP_LOADN then
								stack[a2] = d2
							elseif op2 == VOP_LOADK then
								stack[a2] = k2
							else
								stack[a2] = nil
							end
							return afterCont
						end)
						idx += 2
						continue
					elseif
						op1 == VOP_GETUPVAL
						and not upvalMutable[fArgB[pc1]]
						and op2 == VOP_GETUPVAL
						and not upvalMutable[fArgB[pc2]]
					then
						local a1, u1 = fArgA[pc1], fArgB[pc1]
						local a2, u2 = fArgA[pc2], fArgB[pc2]
						local afterCont: Operation = nil :: any
						bindEffective(nextPcMap[pc2], function(f: Operation)
							afterCont = f
						end)
						applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
							local upvals = ts.fMeta[ts.depth].upvals
							stack[a1], stack[a2] = upvals[u1], upvals[u2]
							return afterCont
						end)
						idx += 2
						continue
					elseif (op1 == VOP_ADDK or op1 == VOP_SUBK) and (op2 == VOP_ADDK or op2 == VOP_SUBK) then
						local a1, b1, k1: number = fArgA[pc1], fArgB[pc1], fAuxVal[pc1]
						local a2, b2, k2: number = fArgA[pc2], fArgB[pc2], fAuxVal[pc2]
						if op1 == VOP_SUBK then
							k1 = -k1
						end
						if op2 == VOP_SUBK then
							k2 = -k2
						end
						local afterCont: Operation = nil :: any
						bindEffective(nextPcMap[pc2], function(f: Operation)
							afterCont = f
						end)
						local slow1, slow2 = opsByPc[pc1], opsByPc[pc2]
						applyOverride(pc1, function(stack: Stack): any
							local x1 = stack[b1]
							if type(x1) == "number" then
								stack[a1] = x1 + k1
								local x2 = stack[b2]
								if type(x2) == "number" then
									stack[a2] = x2 + k2
									return afterCont
								end
								return slow2
							end
							return slow1
						end)
						idx += 2
						continue
					elseif
						(op1 == VOP_ADD or op1 == VOP_SUB or op1 == VOP_MUL)
						and op2 == VOP_RETURN
						and fArgB[pc2] == 2
						and fArgA[pc1] == fArgA[pc2]
					then
						local a1, b1, c1 = fArgA[pc1], fArgB[pc1], fArgC[pc1]
						local retOp = opsByPc[pc2]
						local slowOp = opsByPc[pc1]
						applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
							local lhs, rhs = stack[b1], stack[c1]
							if type(lhs) == "number" and type(rhs) == "number" then
								stack[a1] = if op1 == VOP_ADD
									then lhs + rhs
									elseif op1 == VOP_SUB then lhs - rhs
									else lhs * rhs
								return retOp(stack, ts)
							end
							return slowOp(stack, ts)
						end)
						idx += 2
						continue
					end
				end
				idx += 1
			end
		end

		local entryPc = resolveAlias(1)
		local compiled: CompiledProto = {
			entry = effectiveOps[entryPc] or opsByPc[entryPc],
			opsByPc = opsByPc,
			epoch = compiledEpoch,
			env = env,
			isGuarded = isGuarded,
			hasLimits = hasLimits,
			hasOpenTop = pdata.hasOpenTop,
			needsZero = pdata.needsZero,
			maxstacksize = proto.maxstacksize,
			numparams = proto.numparams,
			isvararg = proto.isvararg,
			isSingleRet = isSingleRetProto,
			pdata = pdata,
		}
		selfCompiledRef[1] = compiled
		return compiled
	end

	return compileProtoInternal
end

return table.freeze({
	makeCompiler = makeCompiler,
})
