--!strict
--!native
--!optimize 2
-- Lazy-loaded hot opcode lowering & proto compiler for the block-threaded VM.
-- Split out of Threaded.luau so require("@ouro").VM skips lowering compilation until first execution.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeDefs = require("../BytecodeDefs")
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../Types")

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
	pdata: PredecodedProto,
}

export type LowerHooks = {
	getDispatch: () -> any,
	getGuarded: () -> any,
	getCold: () -> any,
	getLoopKernels: () -> any,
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
local VOP_FORGPREP_INEXT, VOP_FORGPREP_NEXT, VOP_NOP = VOP.FORGPREP_INEXT, VOP.FORGPREP_NEXT, VOP.NOP
local VOP_FORNLOOP_SLOW, VOP_JUMPX, VOP_CMPPROTO = VOP.FORNLOOP_SLOW, VOP.JUMPX, VOP.CMPPROTO

local OP_LENGTHS = BytecodeDefs.opLengths
local typeofFn: (any) -> string = (typeof or type) :: any
local closureMeta = RuntimeEnv.closureMeta
local wrapExtractedValue = RuntimeEnv.wrapExtractedValue
local hostPcall = RuntimeEnv.hostPcall
local lockedMetaMap, HOST_WRAPPERS, envContexts, cleanVmEnvs =
	RuntimeEnv.lockedMetaMap, RuntimeEnv.HOST_WRAPPERS, RuntimeEnv.envContexts, RuntimeEnv.cleanVmEnvs
local resolveShadowedInstanceMethod = RuntimeEnv.resolveShadowedInstanceMethod

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local function makeCompiler(hooks: LowerHooks)
	local getGuarded = hooks.getGuarded
	local getCold = hooks.getCold
	local getLoopKernels = hooks.getLoopKernels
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
	local MAX_ACTIVE_STACK_SLOTS = hooks.MAX_ACTIVE_STACK_SLOTS
	local cachedLoopKernels: any = nil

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
		blockCost: number
	): Operation
		local ops, argA, argB, argC, argD, auxVal =
			pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
		local op, a = ops[pc], argA[pc]
		local isGuarded, hasLimits = ctx.isGuarded, ctx.hasLimits
		local hasWriteLimits = ctx.hasWriteLimits
		local needsWrap = ctx.needsHostWrappers
		local wr = ctx.resourceLimitWrappers
		local bspArg = if hasLimits then pc else 0
		local extraCost = if hasLimits and blockCost > 1 then blockCost - 1 else 0

		-- Bind a normal control-flow continuation (follows transparent aliases & receives fusion/loop overrides).
		local function bindTarget(tpc: number, setter: (Operation) -> ())
			local rt = resolveAlias(tpc)
			local rlist = refsByPc[rt]
			if rlist == nil then
				refsByPc[rt] = { setter }
			else
				rlist[#rlist + 1] = setter
			end
			local existing = opsByPc[rt]
			if existing ~= nil then
				setter(existing)
				return
			end
			local plist = pending[rt]
			if plist == nil then
				pending[rt] = { setter }
			else
				plist[#plist + 1] = setter
			end
		end

		-- Bind an exact single-op OSR bailout target (never bypassed or replaced by fusion/loop overrides).
		local function bindExact(tpc: number, setter: (Operation) -> ())
			local existing = opsByPc[tpc]
			if existing ~= nil then
				setter(existing)
				return
			end
			local plist = pending[tpc]
			if plist == nil then
				pending[tpc] = { setter }
			else
				plist[#plist + 1] = setter
			end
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
						ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, true)
					else
						ts.ic = ic
					end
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
						ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, true)
					else
						ts.ic = ic
					end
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
			return function(stack: Stack): any
				stack[a] = stack[b]
				return cont
			end
		elseif op == VOP_LOADN then
			local n = argD[pc]
			return function(stack: Stack): any
				stack[a] = n
				return cont
			end
		elseif op == VOP_LOADK then
			local k = auxVal[pc]
			return function(stack: Stack): any
				stack[a] = k
				return cont
			end
		elseif op == VOP_LOADNIL then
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
					return cont
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local uv = ts.fMeta[ts.depth].upvals[b]
				stack[a] = uv[1][uv[2]]
				return cont
			end
		elseif op == VOP_SETUPVAL then
			local b = argB[pc]
			return function(stack: Stack, ts: ThreadState): any
				local uv = ts.fMeta[ts.depth].upvals[b]
				uv[1][uv[2]] = stack[a]
				return cont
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
						return cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_SUBK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs - k
						return cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_MULK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs * k
						return cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_MODK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs % k
						return cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_DIVK then
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs / k
						return cont
					end
					return slow(stack, ts, lhs)
				end
			elseif op == VOP_POWK then
				if k == 0.5 then
					return function(stack: Stack, ts: ThreadState): any
						local lhs = stack[b]
						if type(lhs) == "number" then
							stack[a] = if lhs == 0 then lhs else math.sqrt(lhs)
							return cont
						end
						return slow(stack, ts, lhs)
					end
				end
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs ^ k
						return cont
					end
					return slow(stack, ts, lhs)
				end
			else -- VOP_IDIVK
				return function(stack: Stack, ts: ThreadState): any
					local lhs = stack[b]
					if type(lhs) == "number" then
						stack[a] = lhs // k
						return cont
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
						return cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_SUB then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs - rhs
						return cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_MUL then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs * rhs
						return cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_MOD then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs % rhs
						return cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_DIV then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs / rhs
						return cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			elseif op == VOP_POW then
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs ^ rhs
						return cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			else -- VOP_IDIV
				return function(stack: Stack, ts: ThreadState): any
					local lhs, rhs = stack[b], stack[c]
					if type(lhs) == "number" and type(rhs) == "number" then
						stack[a] = lhs // rhs
						return cont
					end
					return execBinarySlowOrMm(ts, pc, op, a, lhs, rhs, nextPc, cont, compiledEpoch, env)
				end
			end
		elseif op == VOP_GETTABLEKS then
			local b, k = argB[pc], auxVal[pc]
			if not isGuarded and not needsWrap then
				return function(stack: Stack, ts: ThreadState): any
					local tbl = stack[b]
					if type(tbl) == "table" and tbl ~= env then
						local val = rawget(tbl, k)
						if val ~= nil then
							stack[a] = val
							return cont
						end
						local mt = lockedMetaMap[tbl] or getmetatable(tbl :: any)
						if type(mt) == "table" then
							local idx = rawget(mt :: { [any]: unknown }, "__index")
							if type(idx) == "table" then
								local v2 = rawget(idx :: { [any]: unknown }, k)
								if v2 ~= nil then
									stack[a] = v2
									return cont
								end
							end
						elseif mt == nil then
							stack[a] = nil
							return cont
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
						local mt = lockedMetaMap[tbl] or getmetatable(tbl :: any)
						if type(mt) == "table" then
							local idx = rawget(mt :: { [any]: unknown }, "__index")
							val = if type(idx) == "table" then rawget(idx :: { [any]: unknown }, k) else nil
						elseif mt == nil then
							stack[a] = nil
							return cont
						end
					end
					if val ~= nil then
						if needsWrap and (type(val) == "function" or type(val) == "table") then
							val = wrapExtractedValue(val, wr)
						end
						stack[a] = val
						return cont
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
						return cont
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
						return cont
					elseif getmetatable(tbl :: any) == nil then
						stack[a] = nil
						return cont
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
						return cont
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
				return function(stack: Stack): any
					stack[a] = resolved
					return cont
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
						ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, true)
					else
						ts.ic = ic
					end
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
							ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc, ic, true)
						else
							ts.ic = ic
						end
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
								ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc + 1, ic, true)
							else
								ts.ic = ic
							end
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
							ts.ic, ts.thr = getGuarded().reloadBudget(ctx, ts, ts.depth, pc + 1, ic, true)
						else
							ts.ic = ic
						end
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
								local cap = if maxstack <= 16 then 16 elseif maxstack <= 32 then 32 else maxstack
								calleeStack = table.create(cap)
								ts.fStack[nd], ts.fStackCap[nd] = calleeStack, cap
								ts.fIsCFrame[nd], ts.fIsPcall[nd], ts.fHasOpenUv[nd], ts.fNvarargs[nd], ts.fOpenUvCount[nd] =
									false, false, false, 0, 0
							elseif ctp.needsZero then
								table.clear(calleeStack)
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
							ts.curStack, ts.nextOp = calleeStack, ctp.entry
							return SWITCH
						end
						return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
					end
					if prefixOp ~= nil then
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
							if not prefixOp(stack, ts) then
								return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
							end
							local fn = stack[a]
							local d = ts.depth
							local selfMeta = ts.fMeta[d]
							local curClosure = ts.fClosure[d]
							local calleeMeta: ClosureMeta?
							local ctp: CompiledProto?
							local curEpoch = ctx.policyEpoch
							if fn == curClosure then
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
									if calleeMeta.pdata == nil then
										calleeMeta.pdata = (ctp :: CompiledProto).pdata
									end
								end
							end
							if calleeMeta ~= nil and ctp ~= nil then
								local curRetCont = if curEpoch ~= compiledEpoch or selfMeta.env ~= env
									then recompileAtPc(ctx, selfMeta, retPc)
									else retCont
								return pushFastArgsAndSwitch(stack, ts, d, fn, calleeMeta, ctp, curRetCont)
							end
							return execCallFallback(ts, callPc, retPc, retCont, a, b, nresults, compiledEpoch, env)
						end
					end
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
						local fn = stack[a]
						local d = ts.depth
						local calleeMeta: ClosureMeta?
						local ctp: CompiledProto?
						if fn == ts.fClosure[d] then
							calleeMeta = ts.fMeta[d]
							ctp = selfCompiledRef[1]
						elseif fn ~= nil then
							calleeMeta = closureMeta[fn]
							if calleeMeta ~= nil and calleeMeta.ctx == ctx and calleeMeta.env == env then
								ctp = calleeMeta.tproto
								if ctp == nil or ctp.epoch ~= compiledEpoch then
									ctp = getCompiledProto(ctx, calleeMeta.proto, env)
									calleeMeta.tproto = ctp
								end
								if calleeMeta.pdata == nil then
									calleeMeta.pdata = (ctp :: CompiledProto).pdata
								end
							end
						end
						if calleeMeta ~= nil and ctp ~= nil then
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
									callPc, retPc, a, nresults, retCont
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
								ts.curStack, ts.nextOp = calleeStack, ctp.entry
								return SWITCH
							end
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
						stack[a1] = obj
						local resolved: any = nil
						local ot = type(obj)
						if ot == "table" and obj ~= env then
							resolved = rawget(obj, methodName)
							if resolved == nil then
								local mt = lockedMetaMap[obj] or getmetatable(obj :: any)
								local idx = if type(mt) == "table"
									then rawget(mt :: { [any]: unknown }, "__index")
									else nil
								resolved = if type(idx) == "table"
									then rawget(idx :: { [any]: unknown }, methodName)
									else nil
							end
						elseif ot == "string" and not blockStr then
							resolved = (string :: any)[methodName]
						end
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
										local cap = if maxstack <= 16 then 16 elseif maxstack <= 32 then 32 else maxstack
										calleeStack = table.create(cap)
										ts.fStack[nd], ts.fStackCap[nd] = calleeStack, cap
										ts.fIsCFrame[nd], ts.fIsPcall[nd], ts.fHasOpenUv[nd], ts.fNvarargs[nd], ts.fOpenUvCount[nd] =
											false, false, false, 0, 0
									elseif tp.needsZero then
										table.clear(calleeStack)
									end
									local np = tp.numparams
									if callArgs == 2 then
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
							local mt = lockedMetaMap[obj] or getmetatable(obj :: any)
							local idx = if type(mt) == "table" then rawget(mt :: { [any]: unknown }, "__index") else nil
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
						if ts.fHasOpenUv[d] then
							closeUpvals(ts, d, 1)
						end
						if d > ts.entryDepth + 1 then
							local callerDepth = d - 1
							local isCFrame = ts.fIsCFrame[callerDepth]
							local isPcallRet = isCFrame and ts.fIsPcall[callerDepth]
							if not isCFrame or isPcallRet then
								local dstD = if isPcallRet then callerDepth - 1 else callerDepth
								local cm = ts.fMeta[dstD]
								if cm.ctx == ctx then
									local callerStack = ts.fStack[dstD]
									local ca, cn = ts.fCallA[dstD], ts.fCallNRes[dstD]
									local r1 = stack[a]
									if isPcallRet then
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
									else
										if cn == 1 then
											callerStack[ca] = r1
										elseif cn < 0 then
											callerStack[ca], ts.fTop[dstD] = r1, ca + 1
										elseif cn > 1 then
											callerStack[ca] = r1
											for i = 1, cn - 1 do
												callerStack[ca + i] = nil
											end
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
									if isPcallRet then
										ts.pcallDepth = ts.fSavedPcallDepth[callerDepth] or 0
										ts.fIsCFrame[callerDepth], ts.fIsPcall[callerDepth], ts.fCFunc[callerDepth], ts.fCName[callerDepth] =
											false, false, nil, nil
									end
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
									ts.fSavedPcallDepth[pd], ts.pcallDepth = ts.pcallDepth, ts.pcallDepth + 1
									local calleeStack = ts.fStack[nd]
									if calleeStack == nil or (ts.fStackCap[nd] or 0) < maxstack then
										local cap = if maxstack <= 16 then 16 elseif maxstack <= 32 then 32 else maxstack
										calleeStack = table.create(cap)
										ts.fStack[nd], ts.fStackCap[nd] = calleeStack, cap
										ts.fIsCFrame[nd], ts.fIsPcall[nd], ts.fHasOpenUv[nd], ts.fNvarargs[nd], ts.fOpenUvCount[nd] =
											false, false, false, 0, 0
									elseif tp.needsZero then
										table.clear(calleeStack)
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
		local hasLoops = false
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
					if t <= ci then
						hasLoops = true
					end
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
		local hasWriteLimits = ctx.hasWriteLimits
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

		-- 2. Lower every single instruction bottom-up so forward continuations resolve directly!
		for idx = #insnPcs, 1, -1 do
			local pc = insnPcs[idx]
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
				nextPcMap[pc],
				compiledEpoch,
				selfCompiledRef,
				blockCosts[pc] or 1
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
					1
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

		-- 3 & 4. Lazy basic-block fusion & host-loop kernel passes (delegated to LoopKernels to keep cold_require lean!)
		local wantOpt = hasLoops or (not hasLimits and not hasWriteLimits and #insnPcs >= 4)
		if wantOpt and cachedLoopKernels ~= false then
			local lk = cachedLoopKernels
			if lk == nil then
				local okLk, loaded = pcall(getLoopKernels)
				if okLk and loaded ~= nil then
					lk = loaded
				else
					cachedLoopKernels = false
				end
			end
			if lk ~= nil then
				if not hasLimits and not hasWriteLimits and #insnPcs >= 2 then
					lk.fuseBasicBlocks(
						ctx,
						pdata,
						env,
						upvalMutable,
						insnPcs,
						nextPcMap,
						jumpTargets,
						opsByPc,
						effectiveOps,
						resolveAlias,
						bindEffective,
						applyOverride,
						closeUpvals
					)
				end
				if hasLoops then
					local overrides = lk.compileLoops(
						ctx,
						proto,
						pdata,
						env,
						upvalMutable,
						insnPcs,
						nextPcMap,
						jumpTargets,
						opsByPc,
						effectiveOps,
						compiledEpoch
					)
					for opc, kernel in overrides do
						applyOverride(opc, kernel)
					end
				end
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
