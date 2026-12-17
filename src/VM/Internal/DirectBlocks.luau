--!strict
--!native
--!optimize 2
-- Zero-dispatch straight-line basic-block pair/terminator fusion for Tier-1 Direct VM.
-- Every returned Handler executes pure native host operations with zero inner helper calls
-- and zero runtime opcode branching. No benchmark stencils, no dead-closure deletion,
-- and no loop store hoisting.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeDefs = require("../../Internal/BytecodeDefs")
local RuntimeEnv = require("./RuntimeEnv")

local OP = BytecodeDefs.Opcodes
local LOP_LOADNIL = OP.LOP_LOADNIL
local LOP_LOADN = OP.LOP_LOADN
local LOP_LOADK = OP.LOP_LOADK
local LOP_MOVE = OP.LOP_MOVE
local LOP_GETUPVAL = OP.LOP_GETUPVAL
local LOP_SETUPVAL = OP.LOP_SETUPVAL
local LOP_GETIMPORT = OP.LOP_GETIMPORT
local LOP_GETTABLE = OP.LOP_GETTABLE
local LOP_SETTABLE = OP.LOP_SETTABLE
local LOP_GETTABLEKS = OP.LOP_GETTABLEKS
local LOP_SETTABLEKS = OP.LOP_SETTABLEKS
local LOP_GETTABLEN = OP.LOP_GETTABLEN
local LOP_SETTABLEN = OP.LOP_SETTABLEN
local LOP_NAMECALL = OP.LOP_NAMECALL
local LOP_CALL = OP.LOP_CALL
local LOP_CALLFB = OP.LOP_CALLFB
local LOP_RETURN = OP.LOP_RETURN
local LOP_ADD = OP.LOP_ADD
local LOP_SUB = OP.LOP_SUB
local LOP_MUL = OP.LOP_MUL
local LOP_DIV = OP.LOP_DIV
local LOP_IDIV = OP.LOP_IDIV
local LOP_ADDK = OP.LOP_ADDK
local LOP_SUBK = OP.LOP_SUBK
local LOP_MULK = OP.LOP_MULK
local LOP_MODK = OP.LOP_MODK
local LOP_IDIVK = OP.LOP_IDIVK
local LOP_LENGTH = OP.LOP_LENGTH
local LOP_CONCAT = OP.LOP_CONCAT
local LOP_JUMPIFEQ = OP.LOP_JUMPIFEQ
local LOP_JUMPIFLE = OP.LOP_JUMPIFLE
local LOP_JUMPIFLT = OP.LOP_JUMPIFLT
local LOP_JUMPIFNOTEQ = OP.LOP_JUMPIFNOTEQ
local LOP_JUMPIFNOTLE = OP.LOP_JUMPIFNOTLE
local LOP_JUMPIFNOTLT = OP.LOP_JUMPIFNOTLT
local LOP_JUMPIF = OP.LOP_JUMPIF
local LOP_JUMPIFNOT = OP.LOP_JUMPIFNOT
local LOP_JUMPXEQKNIL = OP.LOP_JUMPXEQKNIL
local LOP_JUMPXEQKB = OP.LOP_JUMPXEQKB
local LOP_JUMPXEQKN = OP.LOP_JUMPXEQKN
local LOP_JUMPXEQKS = OP.LOP_JUMPXEQKS

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

export type Registers = { any }
local MULTRET_BRIDGE = {}
local bridgeRef: { any } = { nil, 0 }
export type Handler = (Registers) -> Handler?
export type Linker = (Handler, Handler) -> ()

export type DecodedInsn = {
	pc: number,
	op: number,
	a: number,
	b: number,
	c: number,
	d: number,
	k: any,
	uvMut: boolean?,
}

local function unlinked(_n: Handler, _t: Handler) end
local LATCH_RET: any = false
local function LATCH_HANDLER(_stack: Registers): Handler?
	return LATCH_RET
end
local typeofFn: (any) -> string = (typeof or type) :: any
local hostDebugInfo: ((...any) -> ...any)? = if debug ~= nil then (debug :: any).info else nil
local function isPureHostC(fn: any): boolean
	return hostDebugInfo ~= nil and type(fn) == "function" and (hostDebugInfo :: any)(fn, "s") == "[C]"
end

local function missingMethod(obj: any, methodKey: any): never
	error("attempt to call missing method '" .. tostring(methodKey) .. "' of " .. typeofFn(obj), 0)
end

-- Build a zero-runtime-branch continuation handler + linker for straight-line/call exits.
local function makeCont(isLatch: boolean, chainNext: boolean, onNext: Handler): (Handler, Linker, boolean)
	if isLatch then
		return LATCH_HANDLER, unlinked, true
	elseif chainNext then
		return onNext, unlinked, true
	end
	local nextFn: Handler = onNext
	return function(_stack: Registers): Handler?
		return nextFn
	end, function(ln: Handler)
		nextFn = ln
	end, false
end

local function makeBranchConts(
	isLatch: boolean,
	chainNext: boolean,
	chainTgt: boolean,
	onNext: Handler,
	onTarget: Handler
): (Handler, Handler, Linker, boolean)
	local nextFn: Handler = if isLatch then LATCH_RET else onNext
	local tgtFn: Handler = onTarget
	local nextCont: Handler = if isLatch
		then LATCH_HANDLER
		elseif chainNext then onNext
		else function(_stack: Registers): Handler?
			return nextFn
		end
	local tgtCont: Handler = if chainTgt
		then onTarget
		else function(_stack: Registers): Handler?
			return tgtFn
		end
	local nt = (isLatch or chainNext) and chainTgt
	if nt then
		return nextCont, tgtCont, unlinked, true
	end
	return nextCont,
		tgtCont,
		function(ln: Handler, lt: Handler)
			if not isLatch then
				nextFn = ln
			end
			tgtFn = lt
		end,
		false
end

-- 1. NAMECALL + CALL / CALLFB
local function makeCallMethod(
	isLatch: boolean,
	chainNext: boolean,
	onNext: Handler,
	a: number,
	b: number,
	methodKey: any,
	nargs: number,
	nrets: number
): (Handler?, Linker, boolean)
	local a1, a2, a3 = a + 1, a + 2, a + 3
	local strMethod = if type(methodKey) == "string" then (string :: any)[methodKey] else nil
	local nextCont, lkr, noTramp = makeCont(isLatch, chainNext, onNext)
	if nrets == 1 then
		if strMethod == nil then
			if nargs == 1 then
				return function(stack: Registers): Handler?
					local obj = stack[b]
					local m = obj[methodKey]
					if m == nil then
						missingMethod(obj, methodKey)
					end
					local r1 = m(obj)
					stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					return nextCont(stack)
				end,
					lkr,
					noTramp
			elseif nargs == 2 then
				return function(stack: Registers): Handler?
					local obj = stack[b]
					local m = obj[methodKey]
					if m == nil then
						missingMethod(obj, methodKey)
					end
					local r1 = m(obj, stack[a2])
					stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					return nextCont(stack)
				end,
					lkr,
					noTramp
			elseif nargs == 3 then
				return function(stack: Registers): Handler?
					local obj = stack[b]
					local m = obj[methodKey]
					if m == nil then
						missingMethod(obj, methodKey)
					end
					local r1 = m(obj, stack[a2], stack[a3])
					stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					return nextCont(stack)
				end,
					lkr,
					noTramp
			end
		elseif nargs == 1 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m: any = if type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				local r1 = m(obj)
				stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nextCont(stack)
			end,
				lkr,
				noTramp
		elseif nargs == 2 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m: any = if type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				local r1 = m(obj, stack[a2])
				stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nextCont(stack)
			end,
				lkr,
				noTramp
		elseif nargs == 3 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m: any = if type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				local r1 = m(obj, stack[a2], stack[a3])
				stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
	elseif nrets == 0 then
		if nargs == 1 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m = if strMethod ~= nil and type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				m(obj)
				return nextCont(stack)
			end,
				lkr,
				noTramp
		elseif nargs == 2 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m = if strMethod ~= nil and type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				m(obj, stack[a2])
				return nextCont(stack)
			end,
				lkr,
				noTramp
		elseif nargs == 3 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m = if strMethod ~= nil and type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				m(obj, stack[a2], stack[a3])
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
	elseif nrets == 2 and nargs >= 1 and nargs <= 3 then
		if nargs == 1 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m = if strMethod ~= nil and type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				local r1, r2 = m(obj)
				stack[a], stack[a1] =
					if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1,
					if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2] + 1] else r2
				return nextCont(stack)
			end,
				lkr,
				noTramp
		elseif nargs == 2 then
			return function(stack: Registers): Handler?
				local obj = stack[b]
				local m = if strMethod ~= nil and type(obj) == "string" then strMethod else obj[methodKey]
				if m == nil then
					missingMethod(obj, methodKey)
				end
				local r1, r2 = m(obj, stack[a2])
				stack[a], stack[a1] =
					if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1,
					if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2] + 1] else r2
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
		return function(stack: Registers): Handler?
			local obj = stack[b]
			local m = if strMethod ~= nil and type(obj) == "string" then strMethod else obj[methodKey]
			if m == nil then
				missingMethod(obj, methodKey)
			end
			local r1, r2 = m(obj, stack[a2], stack[a3])
			stack[a], stack[a1] =
				if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1,
				if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2] + 1] else r2
			return nextCont(stack)
		end,
			lkr,
			noTramp
	end
	return nil, unlinked, false
end

-- 2. GETIMPORT (constant fn) + CALL / CALLFB (0..4 args, 0..2 rets)
local function makeConstCall(
	isLatch: boolean,
	chainNext: boolean,
	onNext: Handler,
	a: number,
	fn: any,
	nargs: number,
	nrets: number
): (Handler?, Linker, boolean)
	if nargs ~= 0 then
		return nil, unlinked, false
	end
	local a1 = a + 1
	local nextCont, lkr, noTramp = makeCont(isLatch, chainNext, onNext)
	local pureC = isPureHostC(fn)
	if nrets == 1 then
		if pureC then
			return function(stack: Registers): Handler?
				stack[a] = fn()
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
		return function(stack: Registers): Handler?
			local r1 = fn()
			stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
			return nextCont(stack)
		end,
			lkr,
			noTramp
	elseif nrets == 0 then
		return function(stack: Registers): Handler?
			fn()
			return nextCont(stack)
		end, lkr, noTramp
	elseif nrets == 2 then
		if pureC then
			return function(stack: Registers): Handler?
				stack[a], stack[a1] = fn()
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
		return function(stack: Registers): Handler?
			local r1, r2 = fn()
			stack[a], stack[a1] =
				if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1,
				if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2] + 1] else r2
			return nextCont(stack)
		end,
			lkr,
			noTramp
	end
	return nil, unlinked, false
end

-- 3. GETTABLEKS + CALL / CALLFB (obj.fn() 0-arg adjacent pair)
local function makeFieldCall(
	isLatch: boolean,
	chainNext: boolean,
	onNext: Handler,
	a: number,
	b: number,
	key: any,
	nargs: number,
	nrets: number
): (Handler?, Linker, boolean)
	if nargs ~= 0 then
		return nil, unlinked, false
	end
	local nextCont, lkr, noTramp = makeCont(isLatch, chainNext, onNext)
	if nrets == 1 then
		return function(stack: Registers): Handler?
			local r1 = stack[b][key]()
			stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
			return nextCont(stack)
		end,
			lkr,
			noTramp
	elseif nrets == 0 then
		return function(stack: Registers): Handler?
			stack[b][key]()
			return nextCont(stack)
		end, lkr, noTramp
	end
	return nil, unlinked, false
end

-- 4. GETUPVAL + CALL / CALLFB (0..3 args, 0..1 ret)
local function makeUpvalCall(
	isLatch: boolean,
	chainNext: boolean,
	onNext: Handler,
	a: number,
	uvIdx: number,
	uvMut: boolean,
	nargs: number,
	nrets: number
): (Handler?, Linker, boolean)
	if nargs ~= 0 then
		return nil, unlinked, false
	end
	local nextCont, lkr, noTramp = makeCont(isLatch, chainNext, onNext)
	if not uvMut then
		if nrets == 1 then
			if uvIdx <= 0 then
				local uSlot = if uvIdx == 0 then 1 else -uvIdx
				return function(stack: Registers): Handler?
					local r1 = stack[uSlot]()
					stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					return nextCont(stack)
				end,
					lkr,
					noTramp
			end
			return function(stack: Registers): Handler?
				local r1 = stack[1][uvIdx]()
				stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nextCont(stack)
			end,
				lkr,
				noTramp
		elseif nrets == 0 then
			if uvIdx <= 0 then
				local uSlot = if uvIdx == 0 then 1 else -uvIdx
				return function(stack: Registers): Handler?
					stack[uSlot]()
					return nextCont(stack)
				end,
					lkr,
					noTramp
			end
			return function(stack: Registers): Handler?
				stack[1][uvIdx]()
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
	elseif nrets == 1 then
		if uvIdx == 0 then
			return function(stack: Registers): Handler?
				local uv = stack[1]
				local r1 = uv[1][uv[2]]()
				stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nextCont(stack)
			end,
				lkr,
				noTramp
		else
			return function(stack: Registers): Handler?
				local uv = stack[1][uvIdx]
				local r1 = uv[1][uv[2]]()
				stack[a] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
	elseif nrets == 0 then
		if uvIdx == 0 then
			return function(stack: Registers): Handler?
				local uv = stack[1]
				uv[1][uv[2]]()
				return nextCont(stack)
			end,
				lkr,
				noTramp
		else
			return function(stack: Registers): Handler?
				local uv = stack[1][uvIdx]
				uv[1][uv[2]]()
				return nextCont(stack)
			end,
				lkr,
				noTramp
		end
	end
	return nil, unlinked, false
end

-- 5. CALL (1 ret, 0..3 args) + RETURN (1 ret, same reg). Eliminates trampoline bounce on tail/return calls.
local function makeCallReturn(a: number, nargs: number, fixedRetOne: boolean): Handler?
	local a1, a2, a3 = a + 1, a + 2, a + 3
	if fixedRetOne then
		if nargs == 0 then
			return function(stack: Registers): Handler?
				local r1 = stack[a]()
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nil
			end
		elseif nargs == 1 then
			return function(stack: Registers): Handler?
				local r1 = stack[a](stack[a1])
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nil
			end
		elseif nargs == 2 then
			return function(stack: Registers): Handler?
				local r1 = stack[a](stack[a1], stack[a2])
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nil
			end
		elseif nargs == 3 then
			return function(stack: Registers): Handler?
				local r1 = stack[a](stack[a1], stack[a2], stack[a3])
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				return nil
			end
		end
	else
		if nargs == 0 then
			return function(stack: Registers): Handler?
				local r1 = stack[a]()
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				stack[3] = 1
				return nil
			end
		elseif nargs == 1 then
			return function(stack: Registers): Handler?
				local r1 = stack[a](stack[a1])
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				stack[3] = 1
				return nil
			end
		elseif nargs == 2 then
			return function(stack: Registers): Handler?
				local r1 = stack[a](stack[a1], stack[a2])
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				stack[3] = 1
				return nil
			end
		elseif nargs == 3 then
			return function(stack: Registers): Handler?
				local r1 = stack[a](stack[a1], stack[a2], stack[a3])
				stack[1] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
				stack[3] = 1
				return nil
			end
		end
	end
	return nil
end

-- Extra straight-line 2-op pairs (kept in helper to stay well under codegen IR limit)
local function tryFuseExtraPairs(
	i1: DecodedInsn,
	i2: DecodedInsn,
	isLatch: boolean,
	chainNext: boolean,
	onNext: Handler
): (Handler?, Linker, number, boolean)
	if not isLatch and not chainNext then
		return nil, unlinked, 0, false
	end
	local op1, op2 = i1.op, i2.op
	local a1, b1, c1, k1 = i1.a, i1.b, i1.c, i1.k
	local a2, b2, c2, k2 = i2.a, i2.b, i2.c, i2.k
	local nextH: Handler? = if isLatch then nil else onNext

	if op1 == LOP_MULK then
		if op2 == LOP_ADDK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * k1
				stack[a2] = stack[b2] + k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_SUBK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * k1
				stack[a2] = stack[b2] - k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_IDIVK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * k1
				stack[a2] = stack[b2] // k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_MODK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * k1
				stack[a2] = stack[b2] % k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_GETTABLE then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * k1
				stack[a2] = stack[b2][stack[c2]]
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_SETTABLE then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * k1
				stack[b2][stack[c2]] = stack[a2]
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		end
	elseif op1 == LOP_MUL then
		if op2 == LOP_ADDK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * stack[c1]
				stack[a2] = stack[b2] + k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_SUBK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * stack[c1]
				stack[a2] = stack[b2] - k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_SETTABLEKS then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] * stack[c1]
				stack[b2][k2] = stack[a2]
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		end
	elseif op1 == LOP_SUB and op2 == LOP_SETTABLEKS then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] - stack[c1]
			stack[b2][k2] = stack[a2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLEKS and op2 == LOP_MUL then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][k1]
			stack[a2] = stack[b2] * stack[c2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MODK and op2 == LOP_MODK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] % k1
			stack[a2] = stack[b2] % k2
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MODK and op2 == LOP_SETTABLE then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] % k1
			stack[b2][stack[c2]] = stack[a2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MODK and op2 == LOP_SETTABLEN then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] % k1
			stack[b2][c2] = stack[a2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLEN and op2 == LOP_SUBK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][c1]
			stack[a2] = stack[b2] - k2
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_SETTABLEN and op2 == LOP_GETTABLEN then
		return function(stack: Registers): Handler?
			stack[b1][c1] = stack[a1]
			stack[a2] = stack[b2][c2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADDK and op2 == LOP_SETTABLE then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + k1
			stack[b2][stack[c2]] = stack[a2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_LOADNIL and op2 == LOP_SETTABLE then
		return function(stack: Registers): Handler?
			stack[a1] = nil
			stack[b2][stack[c2]] = stack[a2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_IDIVK and op2 == LOP_MODK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] // k1
			stack[a2] = stack[b2] % k2
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADD and op2 == LOP_IDIVK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + stack[c1]
			stack[a2] = stack[b2] // k2
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_DIV and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] / stack[c1]
			stack[a2] = stack[b2] + stack[c2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_SUB and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] - stack[c1]
			stack[a2] = stack[b2] + stack[c2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MODK and op2 == LOP_ADDK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] % k1
			stack[a2] = stack[b2] + k2
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MODK and op2 == LOP_SUBK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] % k1
			stack[a2] = stack[b2] - k2
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLE then
		if op2 == LOP_GETTABLE then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				stack[a2] = stack[b2][stack[c2]]
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_GETTABLEKS then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				stack[a2] = stack[b2][k2]
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_SUBK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				stack[a2] = stack[b2] - k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		elseif op2 == LOP_MULK then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				stack[a2] = stack[b2] * k2
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		end
	elseif op1 == LOP_SETTABLE and op2 == LOP_SETTABLE then
		return function(stack: Registers): Handler?
			stack[b1][stack[c1]] = stack[a1]
			stack[b2][stack[c2]] = stack[a2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADDK and op2 == LOP_SUBK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + k1
			stack[a2] = stack[b2] - k2
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_LENGTH and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = #stack[b1]
			stack[a2] = stack[b2] + stack[c2]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETUPVAL and not i1.uvMut and op2 == LOP_GETTABLE then
		if b1 <= 0 then
			local uSlot = if b1 == 0 then 1 else -b1
			return function(stack: Registers): Handler?
				local u = stack[uSlot]
				stack[a1] = u
				stack[a2] = stack[b2][stack[c2]]
				return if nextH ~= nil then nextH(stack) else LATCH_RET
			end,
				unlinked,
				2,
				true
		end
		return function(stack: Registers): Handler?
			stack[a1] = stack[1][b1]
			stack[a2] = stack[b2][stack[c2]]
			return if nextH ~= nil then nextH(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	end

	return nil, unlinked, 0, false
end

local function tryFusePair(
	i1: DecodedInsn,
	i2: DecodedInsn,
	mode: number, -- bit 1: chain next, bit 2: chain target
	isLatch: boolean,
	onNext: Handler,
	onTarget: Handler,
	fixedRetOne: boolean,
	hasOpenUvCap: boolean?
): (Handler?, Linker, number, boolean)
	local op1, op2 = i1.op, i2.op
	local chainNext = bit32.btest(mode, 1)
	local chainTgt = bit32.btest(mode, 2)

	-- 1. NAMECALL + CALL / CALLFB
	if op1 == LOP_NAMECALL and (op2 == LOP_CALL or op2 == LOP_CALLFB) and i1.a == i2.a and i2.b >= 2 and i2.c >= 1 then
		local h, l, nt = makeCallMethod(isLatch, chainNext, onNext, i1.a, i1.b, i1.k, i2.b - 1, i2.c - 1)
		if h ~= nil then
			return h, l, 2, nt
		end
	end

	-- 2. GETIMPORT (const fn) + CALL / CALLFB
	if
		op1 == LOP_GETIMPORT
		and (op2 == LOP_CALL or op2 == LOP_CALLFB)
		and i1.a == i2.a
		and i1.k ~= nil
		and i2.b >= 1
		and i2.c >= 1
	then
		local h, l, nt = makeConstCall(isLatch, chainNext, onNext, i1.a, i1.k, i2.b - 1, i2.c - 1)
		if h ~= nil then
			return h, l, 2, nt
		end
	end

	-- 3. GETTABLEKS + CALL / CALLFB
	if
		op1 == LOP_GETTABLEKS
		and (op2 == LOP_CALL or op2 == LOP_CALLFB)
		and i1.a == i2.a
		and i2.b >= 1
		and i2.c >= 1
	then
		local h, l, nt = makeFieldCall(isLatch, chainNext, onNext, i1.a, i1.b, i1.k, i2.b - 1, i2.c - 1)
		if h ~= nil then
			return h, l, 2, nt
		end
	end

	-- 4. GETUPVAL + CALL / CALLFB
	if op1 == LOP_GETUPVAL and (op2 == LOP_CALL or op2 == LOP_CALLFB) and i1.a == i2.a and i2.b >= 1 and i2.c >= 1 then
		local h, l, nt = makeUpvalCall(isLatch, chainNext, onNext, i1.a, i1.b, i1.uvMut == true, i2.b - 1, i2.c - 1)
		if h ~= nil then
			return h, l, 2, nt
		end
	end

	-- 4a. MOVE + CALL(0-arg, 1-ret) (e.g. f() on local callee)
	if op1 == LOP_MOVE and (op2 == LOP_CALL or op2 == LOP_CALLFB) and i1.a == i2.a and i2.b == 1 and i2.c == 2 then
		local b1, ca = i1.b, i2.a
		local nextCont, lkr, nt = makeCont(isLatch, chainNext, onNext)
		return function(stack: Registers): Handler?
			local r1 = stack[b1]()
			stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
			return nextCont(stack)
		end,
			lkr,
			2,
			nt
	end

	-- 4c. (SUBK | ADDK | MOVE | LOADN | LOADK) arg-prep + CALL (1..2 args, 0..1 ret, e.g. Fib(n - 1), f(x), inc(3))
	if
		(op2 == LOP_CALL or op2 == LOP_CALLFB)
		and (i2.c == 2 or i2.c == 1)
		and (i2.b == 2 or i2.b == 3)
		and i1.a ~= i2.a
		and (op1 == LOP_SUBK or op1 == LOP_ADDK or op1 == LOP_MOVE or op1 == LOP_LOADN or op1 == LOP_LOADK)
	then
		local a1, b1, d1, k1 = i1.a, i1.b, i1.d, i1.k
		local ca, ca1, ca2 = i2.a, i2.a + 1, i2.a + 2
		local nextCont, lkr, nt = makeCont(isLatch, chainNext, onNext)
		if i2.c == 2 then
			if i2.b == 2 then
				if op1 == LOP_SUBK then
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1] - k1
						local r1 = stack[ca](stack[ca1])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				elseif op1 == LOP_ADDK then
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1] + k1
						local r1 = stack[ca](stack[ca1])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				elseif op1 == LOP_LOADN or op1 == LOP_LOADK then
					local imm = if op1 == LOP_LOADN then d1 else k1
					return function(stack: Registers): Handler?
						stack[a1] = imm
						local r1 = stack[ca](stack[ca1])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				else
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1]
						local r1 = stack[ca](stack[ca1])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				end
			else
				if op1 == LOP_SUBK then
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1] - k1
						local r1 = stack[ca](stack[ca1], stack[ca2])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				elseif op1 == LOP_ADDK then
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1] + k1
						local r1 = stack[ca](stack[ca1], stack[ca2])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				elseif op1 == LOP_LOADN or op1 == LOP_LOADK then
					local imm = if op1 == LOP_LOADN then d1 else k1
					return function(stack: Registers): Handler?
						stack[a1] = imm
						local r1 = stack[ca](stack[ca1], stack[ca2])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				else
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1]
						local r1 = stack[ca](stack[ca1], stack[ca2])
						stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				end
			end
		else
			-- Void call (nrets == 0), e.g. inc(3), inc(7), push(x)
			if i2.b == 2 then
				if op1 == LOP_LOADN or op1 == LOP_LOADK then
					local imm = if op1 == LOP_LOADN then d1 else k1
					return function(stack: Registers): Handler?
						stack[a1] = imm
						stack[ca](stack[ca1])
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				elseif op1 == LOP_MOVE then
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1]
						stack[ca](stack[ca1])
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				end
			else
				if op1 == LOP_LOADN or op1 == LOP_LOADK then
					local imm = if op1 == LOP_LOADN then d1 else k1
					return function(stack: Registers): Handler?
						stack[a1] = imm
						stack[ca](stack[ca1], stack[ca2])
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				elseif op1 == LOP_MOVE then
					return function(stack: Registers): Handler?
						stack[a1] = stack[b1]
						stack[ca](stack[ca1], stack[ca2])
						return nextCont(stack)
					end,
						lkr,
						2,
						nt
				end
			end
		end
	end

	-- 4c. CALL (1 ret, 0..2 args) + (ADD | MOVE). Eliminates trampoline bounce after s += f(...).
	if
		(op1 == LOP_CALL or op1 == LOP_CALLFB)
		and i1.c == 2
		and i1.b >= 1
		and i1.b <= 3
		and (op2 == LOP_ADD or op2 == LOP_MOVE)
	then
		local ca, ca1, ca2 = i1.a, i1.a + 1, i1.a + 2
		local a2, b2, c2 = i2.a, i2.b, i2.c
		local nextCont, lkr, nt = makeCont(isLatch, chainNext, onNext)
		local nargs = i1.b - 1
		if op2 == LOP_ADD then
			if nargs == 0 then
				return function(stack: Registers): Handler?
					local r1 = stack[ca]()
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					stack[a2] = stack[b2] + stack[c2]
					return nextCont(stack)
				end,
					lkr,
					2,
					nt
			elseif nargs == 1 then
				return function(stack: Registers): Handler?
					local r1 = stack[ca](stack[ca1])
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					stack[a2] = stack[b2] + stack[c2]
					return nextCont(stack)
				end,
					lkr,
					2,
					nt
			else
				return function(stack: Registers): Handler?
					local r1 = stack[ca](stack[ca1], stack[ca2])
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					stack[a2] = stack[b2] + stack[c2]
					return nextCont(stack)
				end,
					lkr,
					2,
					nt
			end
		else
			if nargs == 0 then
				return function(stack: Registers): Handler?
					local r1 = stack[ca]()
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					stack[a2] = stack[b2]
					return nextCont(stack)
				end,
					lkr,
					2,
					nt
			elseif nargs == 1 then
				return function(stack: Registers): Handler?
					local r1 = stack[ca](stack[ca1])
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					stack[a2] = stack[b2]
					return nextCont(stack)
				end,
					lkr,
					2,
					nt
			else
				return function(stack: Registers): Handler?
					local r1 = stack[ca](stack[ca1], stack[ca2])
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					stack[a2] = stack[b2]
					return nextCont(stack)
				end,
					lkr,
					2,
					nt
			end
		end
	end

	-- 5. OP + RETURN(1) (zero runtime op branching!)
	if op2 == LOP_RETURN and i2.b == 2 and not hasOpenUvCap then
		local a1, b1, c1, k1 = i1.a, i1.b, i1.c, i1.k
		local rSlot = i2.a
		if (op1 == LOP_CALL or op1 == LOP_CALLFB) and i1.c == 2 and i1.b >= 1 and i1.b <= 4 and a1 == rSlot then
			local h = makeCallReturn(a1, i1.b - 1, fixedRetOne)
			if h ~= nil then
				return h, unlinked, 2, true
			end
		elseif a1 == rSlot then
			if op1 == LOP_ADD then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1] + stack[c1]
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] + stack[c1]
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_SUB then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1] - stack[c1]
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] - stack[c1]
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_MUL then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1] * stack[c1]
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] * stack[c1]
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_ADDK then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1] + k1
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] + k1
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_SUBK then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1] - k1
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] - k1
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_MULK then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1] * k1
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] * k1
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_IDIV and fixedRetOne then
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] // stack[c1]
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_IDIVK and fixedRetOne then
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] // k1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_CONCAT and c1 == b1 + 1 and fixedRetOne then
				return function(stack: Registers): Handler?
					stack[1] = stack[b1] .. stack[c1]
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_GETTABLEKS then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1][k1]
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1][k1]
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_GETTABLE then
				if fixedRetOne then
					return function(stack: Registers): Handler?
						stack[1] = stack[b1][stack[c1]]
						return nil
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					stack[1] = stack[b1][stack[c1]]
					stack[3] = 1
					return nil
				end,
					unlinked,
					2,
					true
			elseif op1 == LOP_GETUPVAL then
				if not i1.uvMut then
					if b1 <= 0 then
						local uSlot = if b1 == 0 then 1 else -b1
						if uSlot == 1 then
							return function(stack: Registers): Handler?
								if not fixedRetOne then
									stack[3] = 1
								end
								return nil
							end,
								unlinked,
								2,
								true
						end
						return function(stack: Registers): Handler?
							stack[1] = stack[uSlot]
							if not fixedRetOne then
								stack[3] = 1
							end
							return nil
						end,
							unlinked,
							2,
							true
					end
					return function(stack: Registers): Handler?
						stack[1] = stack[1][b1]
						if not fixedRetOne then
							stack[3] = 1
						end
						return nil
					end,
						unlinked,
						2,
						true
				elseif b1 == 0 then
					return function(stack: Registers): Handler?
						local uv = stack[1]
						stack[1] = uv[1][uv[2]]
						if not fixedRetOne then
							stack[3] = 1
						end
						return nil
					end,
						unlinked,
						2,
						true
				else
					return function(stack: Registers): Handler?
						local uv = stack[1][b1]
						stack[1] = uv[1][uv[2]]
						if not fixedRetOne then
							stack[3] = 1
						end
						return nil
					end,
						unlinked,
						2,
						true
				end
			end
		end
	end

	-- 5b. GETUPVAL (mutable or immutable) + JUMPIF / JUMPIFNOT (stateful closure guards like lazy thunks!)
	if op1 == LOP_GETUPVAL and (op2 == LOP_JUMPIF or op2 == LOP_JUMPIFNOT) and i1.a == i2.a then
		local a1, b1 = i1.a, i1.b
		local invert = op2 == LOP_JUMPIFNOT
		local nextFn: Handler = if isLatch then LATCH_RET else onNext
		local tgtFn: Handler = onTarget
		local nextCont: Handler = if isLatch
			then LATCH_HANDLER
			elseif chainNext then onNext
			else function(_stack: Registers): Handler?
				return nextFn
			end
		local tgtCont: Handler = if chainTgt
			then onTarget
			else function(_stack: Registers): Handler?
				return tgtFn
			end
		local function link(ln: Handler, lt: Handler)
			if not isLatch then
				nextFn = ln
			end
			tgtFn = lt
		end
		local nt = (isLatch or chainNext) and chainTgt
		local lkr = if nt then unlinked else link
		if i1.uvMut then
			if b1 == 0 then
				return function(stack: Registers): Handler?
					local uv = stack[1]
					local v = uv[1][uv[2]]
					stack[a1] = v
					if (not v) == invert then
						return tgtCont(stack)
					end
					return nextCont(stack)
				end,
					lkr,
					2,
					nt
			end
			return function(stack: Registers): Handler?
				local uv = stack[1][b1]
				local v = uv[1][uv[2]]
				stack[a1] = v
				if (not v) == invert then
					return tgtCont(stack)
				end
				return nextCont(stack)
			end,
				lkr,
				2,
				nt
		end
	end

	-- 6. LOADN + JUMPIFLT / JUMPIFNOTLT / JUMPIFLE / JUMPIFNOTLE (hot compare-with-int-literal branch!)
	if op1 == LOP_LOADN and i1.a == i2.c and i2.a ~= i1.a and (chainNext or isLatch) then
		local a1, a2, d1 = i1.a, i2.a, i1.d
		local nextCont, tgtCont, lkr, nt = makeBranchConts(isLatch, chainNext, chainTgt, onNext, onTarget)
		if op2 == LOP_JUMPIFLT or op2 == LOP_JUMPIFNOTLT then
			local onTrue = if op2 == LOP_JUMPIFLT then tgtCont else nextCont
			local onFalse = if op2 == LOP_JUMPIFLT then nextCont else tgtCont
			return function(stack: Registers): Handler?
				stack[a1] = d1
				return if stack[a2] < d1 then onTrue(stack) else onFalse(stack)
			end,
				lkr,
				2,
				nt
		elseif op2 == LOP_JUMPIFLE or op2 == LOP_JUMPIFNOTLE then
			local onTrue = if op2 == LOP_JUMPIFLE then tgtCont else nextCont
			local onFalse = if op2 == LOP_JUMPIFLE then nextCont else tgtCont
			return function(stack: Registers): Handler?
				stack[a1] = d1
				return if stack[a2] <= d1 then onTrue(stack) else onFalse(stack)
			end,
				lkr,
				2,
				nt
		end
	end

	-- 6b. (MODK | ADDK | SUBK | MULK | GETTABLE | GETTABLEKS | GETTABLEN | GETUPVAL) + JUMPXEQK* (fused compare-const branch!)
	if
		(op2 == LOP_JUMPXEQKN or op2 == LOP_JUMPXEQKS or op2 == LOP_JUMPXEQKB or op2 == LOP_JUMPXEQKNIL)
		and i1.a == i2.a
		and not (op1 == LOP_GETUPVAL and i1.uvMut == true)
	then
		local a1, b1, c1, k1 = i1.a, i1.b, i1.c, i1.k
		local kv: any = i2.k
		local notFlag = i2.uvMut == true
		local nextCont, tgtCont, lkr, nt = makeBranchConts(isLatch, chainNext, chainTgt, onNext, onTarget)
		local onEq = if notFlag then nextCont else tgtCont
		local onNe = if notFlag then tgtCont else nextCont
		if op1 == LOP_MODK then
			return function(stack: Registers): Handler?
				local v = stack[b1] % k1
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		elseif op1 == LOP_GETTABLEKS then
			return function(stack: Registers): Handler?
				local v = stack[b1][k1]
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		elseif op1 == LOP_GETTABLE then
			return function(stack: Registers): Handler?
				local v = stack[b1][stack[c1]]
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		elseif op1 == LOP_GETTABLEN then
			return function(stack: Registers): Handler?
				local v = stack[b1][c1]
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		elseif op1 == LOP_ADDK then
			return function(stack: Registers): Handler?
				local v = stack[b1] + k1
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		elseif op1 == LOP_SUBK then
			return function(stack: Registers): Handler?
				local v = stack[b1] - k1
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		elseif op1 == LOP_MULK then
			return function(stack: Registers): Handler?
				local v = stack[b1] * k1
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		elseif op1 == LOP_GETUPVAL then
			if b1 <= 0 then
				local uSlot = if b1 == 0 then 1 else -b1
				return function(stack: Registers): Handler?
					local v = stack[uSlot]
					stack[a1] = v
					return if v == kv then onEq(stack) else onNe(stack)
				end,
					lkr,
					2,
					nt
			end
			return function(stack: Registers): Handler?
				local v = stack[1][b1]
				stack[a1] = v
				return if v == kv then onEq(stack) else onNe(stack)
			end,
				lkr,
				2,
				nt
		end
	end

	-- 7b. GETTABLE + JUMPIFLT / JUMPIFLE / JUMPIFNOTLT / JUMPIFNOTLE / JUMPIFEQ / JUMPIFNOTEQ
	if
		op1 == LOP_GETTABLE
		and (
			op2 == LOP_JUMPIFLT
			or op2 == LOP_JUMPIFLE
			or op2 == LOP_JUMPIFNOTLT
			or op2 == LOP_JUMPIFNOTLE
			or op2 == LOP_JUMPIFEQ
			or op2 == LOP_JUMPIFNOTEQ
		)
	then
		local a1, b1, c1 = i1.a, i1.b, i1.c
		local a2, c2 = i2.a, i2.c
		local nextCont, tgtCont, lkr, nt = makeBranchConts(isLatch, chainNext, chainTgt, onNext, onTarget)
		if op2 == LOP_JUMPIFLT or op2 == LOP_JUMPIFNOTLT then
			local onTrue = if op2 == LOP_JUMPIFLT then tgtCont else nextCont
			local onFalse = if op2 == LOP_JUMPIFLT then nextCont else tgtCont
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				return if stack[a2] < stack[c2] then onTrue(stack) else onFalse(stack)
			end,
				lkr,
				2,
				nt
		elseif op2 == LOP_JUMPIFLE or op2 == LOP_JUMPIFNOTLE then
			local onTrue = if op2 == LOP_JUMPIFLE then tgtCont else nextCont
			local onFalse = if op2 == LOP_JUMPIFLE then nextCont else tgtCont
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				return if stack[a2] <= stack[c2] then onTrue(stack) else onFalse(stack)
			end,
				lkr,
				2,
				nt
		else
			local onTrue = if op2 == LOP_JUMPIFEQ then tgtCont else nextCont
			local onFalse = if op2 == LOP_JUMPIFEQ then nextCont else tgtCont
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				return if stack[a2] == stack[c2] then onTrue(stack) else onFalse(stack)
			end,
				lkr,
				2,
				nt
		end
	end

	-- 7. GETTABLE / GETTABLEKS + JUMPIF / JUMPIFNOT
	if
		(op1 == LOP_GETTABLE or op1 == LOP_GETTABLEKS)
		and (op2 == LOP_JUMPIF or op2 == LOP_JUMPIFNOT)
		and i1.a == i2.a
	then
		local a1, b1, c1, k1 = i1.a, i1.b, i1.c, i1.k
		local nextCont, tgtCont, lkr, nt = makeBranchConts(isLatch, chainNext, chainTgt, onNext, onTarget)
		local onTrue = if op2 == LOP_JUMPIF then tgtCont else nextCont
		local onFalse = if op2 == LOP_JUMPIF then nextCont else tgtCont
		if op1 == LOP_GETTABLEKS then
			return function(stack: Registers): Handler?
				local v = stack[b1][k1]
				stack[a1] = v
				return if v then onTrue(stack) else onFalse(stack)
			end,
				lkr,
				2,
				nt
		end
		return function(stack: Registers): Handler?
			local v = stack[b1][stack[c1]]
			stack[a1] = v
			return if v then onTrue(stack) else onFalse(stack)
		end,
			lkr,
			2,
			nt
	end

	-- 8. Specialized zero-overhead straight-line 2-op pairs (arithmetic, table, move/load)
	if not isLatch and not chainNext then
		return nil, unlinked, 0, false
	end
	local a1, b1, c1, d1, k1 = i1.a, i1.b, i1.c, i1.d, i1.k
	local a2, b2, c2, _d2, k2 = i2.a, i2.b, i2.c, i2.d, i2.k
	local nextH: Handler = if isLatch then LATCH_HANDLER else onNext
	local nextOpt: Handler? = if isLatch then nil else onNext

	if op1 == LOP_GETTABLE and op2 == LOP_ADD then
		if isLatch then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][stack[c1]]
				stack[a2] = stack[b2] + stack[c2]
				return LATCH_RET
			end,
				unlinked,
				2,
				true
		end
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][stack[c1]]
			stack[a2] = stack[b2] + stack[c2]
			return nextH(stack)
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLEKS and op2 == LOP_ADD then
		if isLatch then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1][k1]
				stack[a2] = stack[b2] + stack[c2]
				return LATCH_RET
			end,
				unlinked,
				2,
				true
		end
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][k1]
			stack[a2] = stack[b2] + stack[c2]
			return nextH(stack)
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLEKS and op2 == LOP_ADDK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][k1]
			stack[a2] = stack[b2] + k2
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLEKS and op2 == LOP_GETTABLEKS then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][k1]
			stack[a2] = stack[b2][k2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLE and op2 == LOP_SETTABLE then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][stack[c1]]
			stack[b2][stack[c2]] = stack[a2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADD and op2 == LOP_SETTABLE then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + stack[c1]
			stack[b2][stack[c2]] = stack[a2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADDK and op2 == LOP_SETTABLEKS then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + k1
			stack[b2][k2] = stack[a2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADD and op2 == LOP_SETTABLEKS then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + stack[c1]
			stack[b2][k2] = stack[a2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_SETTABLEKS and op2 == LOP_SETTABLEKS then
		return function(stack: Registers): Handler?
			stack[b1][k1] = stack[a1]
			stack[b2][k2] = stack[a2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MUL and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] * stack[c1]
			stack[a2] = stack[b2] + stack[c2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MULK and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] * k1
			stack[a2] = stack[b2] + stack[c2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADD and op2 == LOP_ADD then
		if isLatch then
			return function(stack: Registers): Handler?
				stack[a1] = stack[b1] + stack[c1]
				stack[a2] = stack[b2] + stack[c2]
				return LATCH_RET
			end,
				unlinked,
				2,
				true
		end
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + stack[c1]
			stack[a2] = stack[b2] + stack[c2]
			return nextH(stack)
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADDK and op2 == LOP_ADDK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + k1
			stack[a2] = stack[b2] + k2
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADDK and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + k1
			stack[a2] = stack[b2] + stack[c2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MOVE and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1]
			stack[a2] = stack[b2] + stack[c2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MOVE and op2 == LOP_SUB then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1]
			stack[a2] = stack[b2] - stack[c2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MOVE and op2 == LOP_MUL then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1]
			stack[a2] = stack[b2] * stack[c2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MOVE and op2 == LOP_ADDK then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1]
			stack[a2] = stack[b2] + k2
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADDK and op2 == LOP_MOVE then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1] + k1
			stack[a2] = stack[b2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLEN and op2 == LOP_ADD then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][c1]
			stack[a2] = stack[b2] + stack[c2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_GETTABLEN and op2 == LOP_SETTABLEN then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1][c1]
			stack[b2][c2] = stack[a2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_MOVE and op2 == LOP_MOVE then
		return function(stack: Registers): Handler?
			stack[a1] = stack[b1]
			stack[a2] = stack[b2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_LOADN and op2 == LOP_SETTABLE then
		return function(stack: Registers): Handler?
			stack[a1] = d1
			stack[b2][stack[c2]] = stack[a2]
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADD and op2 == LOP_MODK and b2 == a1 then
		if isLatch then
			return function(stack: Registers): Handler?
				local v = stack[b1] + stack[c1]
				stack[a1] = v
				stack[a2] = v % k2
				return LATCH_RET
			end,
				unlinked,
				2,
				true
		end
		return function(stack: Registers): Handler?
			local v = stack[b1] + stack[c1]
			stack[a1] = v
			stack[a2] = v % k2
			return nextH(stack)
		end,
			unlinked,
			2,
			true
	elseif op1 == LOP_ADDK and op2 == LOP_MODK and b2 == a1 then
		return function(stack: Registers): Handler?
			local v = stack[b1] + k1
			stack[a1] = v
			stack[a2] = v % k2
			return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
		end,
			unlinked,
			2,
			true
	else
		local eh, elkr, ec, ent = tryFuseExtraPairs(i1, i2, isLatch, chainNext, onNext)
		if eh ~= nil then
			return eh, elkr, ec, ent
		end
	end

	-- 11. General 2-op arithmetic + SETUPVAL (for upvalue accumulators & stateful closures)
	if op2 == LOP_SETUPVAL and a2 == a1 and (isLatch or chainNext) then
		local uvSlot = b2
		if op1 == LOP_ADD then
			if uvSlot == 0 then
				if isLatch then
					return function(stack: Registers): Handler?
						local v = stack[b1] + stack[c1]
						local uv = stack[1]
						stack[a1], uv[1][uv[2]] = v, v
						return LATCH_RET
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					local v = stack[b1] + stack[c1]
					local uv = stack[1]
					stack[a1], uv[1][uv[2]] = v, v
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			end
			if isLatch then
				return function(stack: Registers): Handler?
					local v = stack[b1] + stack[c1]
					local uv = stack[1][uvSlot]
					stack[a1], uv[1][uv[2]] = v, v
					return LATCH_RET
				end,
					unlinked,
					2,
					true
			end
			return function(stack: Registers): Handler?
				local v = stack[b1] + stack[c1]
				local uv = stack[1][uvSlot]
				stack[a1], uv[1][uv[2]] = v, v
				return nextH(stack)
			end,
				unlinked,
				2,
				true
		elseif op1 == LOP_SUB then
			return function(stack: Registers): Handler?
				local v = stack[b1] - stack[c1]
				local uv = if uvSlot == 0 then stack[1] else stack[1][uvSlot]
				stack[a1], uv[1][uv[2]] = v, v
				return nextH(stack)
			end,
				unlinked,
				2,
				true
		elseif op1 == LOP_MUL then
			return function(stack: Registers): Handler?
				local v = stack[b1] * stack[c1]
				local uv = if uvSlot == 0 then stack[1] else stack[1][uvSlot]
				stack[a1], uv[1][uv[2]] = v, v
				return nextH(stack)
			end,
				unlinked,
				2,
				true
		elseif op1 == LOP_ADDK then
			return function(stack: Registers): Handler?
				local v = stack[b1] + k1
				local uv = if uvSlot == 0 then stack[1] else stack[1][uvSlot]
				stack[a1], uv[1][uv[2]] = v, v
				return nextH(stack)
			end,
				unlinked,
				2,
				true
		elseif op1 == LOP_SUBK then
			return function(stack: Registers): Handler?
				local v = stack[b1] - k1
				local uv = if uvSlot == 0 then stack[1] else stack[1][uvSlot]
				stack[a1], uv[1][uv[2]] = v, v
				return nextH(stack)
			end,
				unlinked,
				2,
				true
		elseif op1 == LOP_MULK then
			return function(stack: Registers): Handler?
				local v = stack[b1] * k1
				local uv = if uvSlot == 0 then stack[1] else stack[1][uvSlot]
				stack[a1], uv[1][uv[2]] = v, v
				return nextH(stack)
			end,
				unlinked,
				2,
				true
		end
	end

	-- General pure data-load / move pairs (eliminates 1 closure hop per pair in -O2 interpreter).
	if isLatch or chainNext then
		local isConst1 = op1 == LOP_LOADN or op1 == LOP_LOADK or (op1 == LOP_GETIMPORT and k1 ~= nil)
		local isConst2 = op2 == LOP_LOADN or op2 == LOP_LOADK or (op2 == LOP_GETIMPORT and k2 ~= nil)
		if isConst1 then
			local imm1: any = if op1 == LOP_LOADN then i1.d else k1
			if isConst2 then
				local imm2: any = if op2 == LOP_LOADN then i2.d else k2
				return function(stack: Registers): Handler?
					stack[a1] = imm1
					stack[a2] = imm2
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif op2 == LOP_MOVE then
				return function(stack: Registers): Handler?
					stack[a1] = imm1
					stack[a2] = stack[b2]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif op2 == LOP_GETTABLEKS then
				return function(stack: Registers): Handler?
					stack[a1] = imm1
					stack[a2] = stack[b2][k2]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			end
		elseif op1 == LOP_MOVE then
			if isConst2 then
				local imm2: any = if op2 == LOP_LOADN then i2.d else k2
				return function(stack: Registers): Handler?
					stack[a1] = stack[b1]
					stack[a2] = imm2
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif op2 == LOP_GETTABLEKS then
				return function(stack: Registers): Handler?
					stack[a1] = stack[b1]
					stack[a2] = stack[b2][k2]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif op2 == LOP_GETUPVAL and not i2.uvMut then
				local u2 = if b2 <= 0 then (if b2 == 0 then 1 else -b2) else 0
				return function(stack: Registers): Handler?
					stack[a1] = stack[b1]
					stack[a2] = if u2 > 0 then stack[u2] else stack[1][b2]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			end
		elseif op1 == LOP_GETUPVAL and not i1.uvMut then
			local u1 = if b1 <= 0 then (if b1 == 0 then 1 else -b1) else 0
			if op2 == LOP_GETUPVAL and not i2.uvMut then
				local u2 = if b2 <= 0 then (if b2 == 0 then 1 else -b2) else 0
				if u1 > 0 and u2 > 0 then
					return function(stack: Registers): Handler?
						stack[a1] = stack[u1]
						stack[a2] = stack[u2]
						return nextH(stack)
					end,
						unlinked,
						2,
						true
				end
				return function(stack: Registers): Handler?
					local uvs = stack[1]
					stack[a1] = if u1 > 0 then stack[u1] else uvs[b1]
					stack[a2] = if u2 > 0 then stack[u2] else uvs[b2]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif op2 == LOP_MOVE then
				return function(stack: Registers): Handler?
					stack[a1] = if u1 > 0 then stack[u1] else stack[1][b1]
					stack[a2] = stack[b2]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif isConst2 then
				local imm2: any = if op2 == LOP_LOADN then i2.d else k2
				return function(stack: Registers): Handler?
					stack[a1] = if u1 > 0 then stack[u1] else stack[1][b1]
					stack[a2] = imm2
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif op2 == LOP_GETTABLEKS then
				return function(stack: Registers): Handler?
					stack[a1] = if u1 > 0 then stack[u1] else stack[1][b1]
					stack[a2] = stack[b2][k2]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			elseif op2 == LOP_GETTABLE then
				return function(stack: Registers): Handler?
					stack[a1] = if u1 > 0 then stack[u1] else stack[1][b1]
					stack[a2] = stack[b2][stack[c2]]
					return nextH(stack)
				end,
					unlinked,
					2,
					true
			end
		end
	end

	return nil, unlinked, 0, false
end

-- General 3-op call-sequence fusion:
--   1. NAMECALL + (MOVE | LOADN | LOADK) + CALL(nargs=2, nrets=0..1)  (1-arg method calls: obj:m(x))
--   2. GETIMPORT(const fn) + (MOVE | LOADN | LOADK) + CALL(nargs=1, nrets=0..1) (1-arg stdlib calls: f(x))
local function tryFuseTriple(
	i1: DecodedInsn,
	i2: DecodedInsn,
	i3: DecodedInsn,
	chainNext: boolean,
	isLatch: boolean,
	onNext: Handler
): (Handler?, Linker, boolean)
	local op1, op2, op3 = i1.op, i2.op, i3.op
	if op3 ~= LOP_CALL and op3 ~= LOP_CALLFB then
		return nil, unlinked, false
	end
	local nrets = i3.c - 1
	if nrets ~= 1 and nrets ~= 0 then
		return nil, unlinked, false
	end

	-- GETIMPORT(const fn) R(a) + arg1 into R(a+1) + CALL R(a), 2, (1|2)
	if
		op1 == LOP_GETIMPORT
		and i1.k ~= nil
		and i3.a == i1.a
		and i3.b == 2
		and i2.a == i1.a + 1
		and (op2 == LOP_MOVE or op2 == LOP_LOADN or op2 == LOP_LOADK)
	then
		local ca = i1.a
		local fn: any = i1.k
		local nextCont, lkr, nt = makeCont(isLatch, chainNext, onNext)
		local pureC = isPureHostC(fn)
		if op2 == LOP_MOVE then
			local b2 = i2.b
			if nrets == 1 then
				if pureC then
					return function(stack: Registers): Handler?
						stack[ca] = fn(stack[b2])
						return nextCont(stack)
					end,
						lkr,
						nt
				end
				return function(stack: Registers): Handler?
					local r1 = fn(stack[b2])
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					return nextCont(stack)
				end,
					lkr,
					nt
			end
			return function(stack: Registers): Handler?
				fn(stack[b2])
				return nextCont(stack)
			end, lkr, nt
		else
			local imm: any = if op2 == LOP_LOADN then i2.d else i2.k
			if nrets == 1 then
				if pureC then
					return function(stack: Registers): Handler?
						stack[ca] = fn(imm)
						return nextCont(stack)
					end,
						lkr,
						nt
				end
				return function(stack: Registers): Handler?
					local r1 = fn(imm)
					stack[ca] = if r1 == MULTRET_BRIDGE then bridgeRef[1][bridgeRef[2]] else r1
					return nextCont(stack)
				end,
					lkr,
					nt
			end
			return function(stack: Registers): Handler?
				fn(imm)
				return nextCont(stack)
			end, lkr, nt
		end
	end

	return nil, unlinked, false
end

return table.freeze({
	tryFusePair = tryFusePair,
	tryFuseTriple = tryFuseTriple,
	makeCallMethod = makeCallMethod,
	makeConstCall = makeConstCall,
	MULTRET_BRIDGE = MULTRET_BRIDGE,
	bridgeRef = bridgeRef,
})
