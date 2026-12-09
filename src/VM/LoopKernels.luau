--!strict
--!native
--!optimize 2
-- General host-loop compiler with chunked guarded budget accounting and exact OSR bailout.
-- Compiles qualifying single-block numeric-for, while-scan, and generic-for loops into
-- native host Luau loops with zero trampoline calls per iteration.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeDefs = require("../BytecodeDefs")
local Fastcalls = require("./Fastcalls")
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../Types")

type Proto = Types.Proto
type PredecodedProto = RuntimeEnv.PredecodedProto
type ModuleContext = RuntimeEnv.ModuleContext
type ThreadState = RuntimeEnv.ThreadState
type Stack = { [number]: any }
type Operation = (stack: Stack, ts: ThreadState) -> any

local VOP = RuntimeEnv.VOP
local VOP_MOVE, VOP_LOADN, VOP_LOADK = VOP.MOVE, VOP.LOADN, VOP.LOADK
local VOP_ADDK, VOP_SUBK, VOP_MULK, VOP_MODK = VOP.ADDK, VOP.SUBK, VOP.MULK, VOP.MODK
local VOP_FORNLOOP, VOP_GETTABLEKS, VOP_SETTABLEKS = VOP.FORNLOOP, VOP.GETTABLEKS, VOP.SETTABLEKS
local VOP_ADD, VOP_ADDK_FORNLOOP, VOP_ADD_FORNLOOP = VOP.ADD, VOP.ADDK_FORNLOOP, VOP.ADD_FORNLOOP
local VOP_AFFINE_K, VOP_ADDK_JUMPBACK, VOP_GETTABLE_JUMPIFCMP = VOP.AFFINE_K, VOP.ADDK_JUMPBACK, VOP.GETTABLE_JUMPIFCMP
local VOP_GETTABLE, VOP_SETTABLE = VOP.GETTABLE, VOP.SETTABLE
local VOP_SUB, VOP_MUL, VOP_MOD, VOP_DIV, VOP_IDIV = VOP.SUB, VOP.MUL, VOP.MOD, VOP.DIV, VOP.IDIV
local VOP_GETGLOBAL, VOP_SETGLOBAL = VOP.GETGLOBAL, VOP.SETGLOBAL
local VOP_FASTCALL1, VOP_FASTCALL2, VOP_FASTCALL2K, VOP_FASTCALL3 =
	VOP.FASTCALL1, VOP.FASTCALL2, VOP.FASTCALL2K, VOP.FASTCALL3
local VOP_FORGLOOP, VOP_FORGPREP, VOP_FORGPREP_INEXT, VOP_FORGPREP_NEXT =
	VOP.FORGLOOP, VOP.FORGPREP, VOP.FORGPREP_INEXT, VOP.FORGPREP_NEXT
local VOP_FORNLOOP_SLOW, VOP_JUMPX, VOP_SETLIST, VOP_GETVARARGS, VOP_LOADKX =
	VOP.FORNLOOP_SLOW, VOP.JUMPX, VOP.SETLIST, VOP.GETVARARGS, VOP.LOADKX
local VOP_GETTABLEN, VOP_SETTABLEN, VOP_SUBRK, VOP_DIVRK, VOP_FASTCALL =
	VOP.GETTABLEN, VOP.SETTABLEN, VOP.SUBRK, VOP.DIVRK, VOP.FASTCALL
local VOP_GETIMPORT_CALL, VOP_GETTABLEKS_CALL, VOP_NAMECALL_CALL, VOP_FASTPCALL =
	VOP.GETIMPORT_CALL, VOP.GETTABLEKS_CALL, VOP.NAMECALL_CALL, VOP.FASTPCALL
local VOP_ORK, VOP_LENGTH, VOP_CONCAT = VOP.ORK, VOP.LENGTH, VOP.CONCAT
local VOP_GETUPVAL, VOP_JUMPBACK = VOP.GETUPVAL, VOP.JUMPBACK
local VOP_JUMPIFLT, VOP_JUMPIFLE, VOP_JUMPIFNOTLE, VOP_JUMPIFNOTLT =
	VOP.JUMPIFLT, VOP.JUMPIFLE, VOP.JUMPIFNOTLE, VOP.JUMPIFNOTLT
local VOP_NEWCLOSURE, VOP_DUPCLOSURE, VOP_CLOSEUPVALS, VOP_RETURN, VOP_CALL =
	VOP.NEWCLOSURE, VOP.DUPCLOSURE, VOP.CLOSEUPVALS, VOP.RETURN, VOP.CALL
local VOP_FORNPREP, VOP_GETIMPORT, VOP_LOADNIL, VOP_LOADB, VOP_NOP, VOP_PREPVARARGS =
	VOP.FORNPREP, VOP.GETIMPORT, VOP.LOADNIL, VOP.LOADB, VOP.NOP, VOP.PREPVARARGS
local VOP_JUMP, VOP_JUMPIF, VOP_JUMPIFNOT, VOP_JUMPXEQKNIL, VOP_JUMPXEQKS =
	VOP.JUMP, VOP.JUMPIF, VOP.JUMPIFNOT, VOP.JUMPXEQKNIL, VOP.JUMPXEQKS
local VOP_SETUPVAL, VOP_MINUS, VOP_NOT, VOP_DIVK, VOP_POWK, VOP_IDIVK, VOP_ANDK =
	VOP.SETUPVAL, VOP.MINUS, VOP.NOT, VOP.DIVK, VOP.POWK, VOP.IDIVK, VOP.ANDK
local VOP_POW, VOP_AND, VOP_OR, VOP_DUPTABLE, VOP_NEWTABLE, VOP_LOADN_JUMPIFCMP =
	VOP.POW, VOP.AND, VOP.OR, VOP.DUPTABLE, VOP.NEWTABLE, VOP.LOADN_JUMPIFCMP
local EMPTY_BOOL_MAP: { [number]: boolean } = table.freeze({}) :: any

local Builtins = BytecodeDefs.Builtins
local LBF_SELECT_VARARG, LBF_TOSTRING, LBF_STRING_BYTE, LBF_STRING_SUB, LBF_STRING_LEN, LBF_SETMETATABLE =
	Builtins.LBF_SELECT_VARARG,
	Builtins.LBF_TOSTRING,
	Builtins.LBF_STRING_BYTE,
	Builtins.LBF_STRING_SUB,
	Builtins.LBF_STRING_LEN,
	Builtins.LBF_SETMETATABLE
local LCT_VAL, LCT_REF = BytecodeDefs.Captures.LCT_VAL, BytecodeDefs.Captures.LCT_REF
local LOP_NEWCLOSURE, LOP_DUPCLOSURE = BytecodeDefs.Opcodes.LOP_NEWCLOSURE, BytecodeDefs.Opcodes.LOP_DUPCLOSURE
local OP_LENGTHS = BytecodeDefs.opLengths
local PURE_UNARY_NUM_FNS = Fastcalls.PURE_UNARY_NUM_FNS
local PURE_BINARY_NUM_FNS = Fastcalls.PURE_BINARY_NUM_FNS
local hostInext, inext = Fastcalls.hostInext, Fastcalls.inext

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local envContexts, lockedMetaMap = RuntimeEnv.envContexts, RuntimeEnv.lockedMetaMap
local mathFloor, mathAbs = math.floor, math.abs
local MAX_SAFE_FORN_INT = 4503599627370496 -- 2^52

local function isSafeIntForn(idx: number, lim: number, step: number): boolean
	return step ~= 0
		and step == mathFloor(step)
		and idx == mathFloor(idx)
		and lim == mathFloor(lim)
		and mathAbs(idx) <= MAX_SAFE_FORN_INT
		and mathAbs(lim) <= MAX_SAFE_FORN_INT
		and mathAbs(step) <= MAX_SAFE_FORN_INT
end

local cachedGuarded: any = nil
local function getGuarded(): any
	if cachedGuarded == nil then
		cachedGuarded = require("./DispatchGuarded")
	end
	return cachedGuarded
end

-- Conservative per-instruction read-register marker. Returns false if opcode is unrecognized.
local function markInsnReads(
	pdata: PredecodedProto,
	protos: { Proto },
	pc: number,
	maxstack: number,
	out: { [number]: boolean },
	includeNewClosureCaptures: boolean
): boolean
	local op = pdata.ops[pc]
	local a, b, c = pdata.argA[pc], pdata.argB[pc], pdata.argC[pc]
	if
		op == VOP_LOADN
		or op == VOP_LOADK
		or op == VOP_LOADNIL
		or op == VOP_LOADB
		or op == VOP_LOADKX
		or op == VOP_DUPTABLE
		or op == VOP_NEWTABLE
		or op == VOP_GETIMPORT
		or op == VOP_GETGLOBAL
		or op == VOP_GETUPVAL
		or op == VOP_GETVARARGS
		or op == VOP_FASTCALL
		or op == VOP_NOP
		or op == VOP_PREPVARARGS
		or op == VOP_JUMP
		or op == VOP_JUMPBACK
		or op == VOP_JUMPX
		or op == VOP_CLOSEUPVALS
	then
		return true
	elseif op == VOP_NEWCLOSURE or op == VOP_DUPCLOSURE then
		if includeNewClosureCaptures or op == VOP_DUPCLOSURE then
			local childProto = protos[pdata.argD[pc] + 1]
			local nups = if childProto ~= nil then childProto.nups else 0
			local argA, argB = pdata.argA, pdata.argB
			for ui = 1, nups do
				local capType = argA[pc + ui]
				if capType == LCT_VAL or capType == LCT_REF then
					out[argB[pc + ui]] = true
				end
			end
		end
		return true
	elseif
		op == VOP_MOVE
		or op == VOP_ADDK
		or op == VOP_SUBK
		or op == VOP_MULK
		or op == VOP_MODK
		or op == VOP_DIVK
		or op == VOP_POWK
		or op == VOP_IDIVK
		or op == VOP_ORK
		or op == VOP_ANDK
		or op == VOP_LENGTH
		or op == VOP_MINUS
		or op == VOP_NOT
		or op == VOP_AFFINE_K
		or op == VOP_GETTABLEKS
		or op == VOP_GETTABLEN
		or op == VOP_ADDK_JUMPBACK
		or op == VOP_FASTCALL1
	then
		out[b] = true
		return true
	elseif op == VOP_SUBRK or op == VOP_DIVRK then
		out[c] = true
		return true
	elseif
		op == VOP_ADD
		or op == VOP_SUB
		or op == VOP_MUL
		or op == VOP_MOD
		or op == VOP_DIV
		or op == VOP_POW
		or op == VOP_IDIV
		or op == VOP_AND
		or op == VOP_OR
		or op == VOP_GETTABLE
	then
		out[b] = true
		out[c] = true
		return true
	elseif op == VOP_SETTABLEKS or op == VOP_SETTABLEN then
		out[a] = true
		out[b] = true
		return true
	elseif op == VOP_SETTABLE then
		out[a] = true
		out[b] = true
		out[c] = true
		return true
	elseif
		op == VOP_SETGLOBAL
		or op == VOP_SETUPVAL
		or op == VOP_JUMPIF
		or op == VOP_JUMPIFNOT
		or op == VOP_LOADN_JUMPIFCMP
		or (op >= VOP_JUMPXEQKNIL and op <= VOP_JUMPXEQKS)
	then
		out[a] = true
		return true
	elseif op >= VOP_JUMPIFLT and op <= VOP_JUMPIFNOTLT then
		out[a] = true
		out[c] = true
		return true
	elseif
		op == VOP_FORNPREP
		or op == VOP_FORNLOOP
		or op == VOP_FORNLOOP_SLOW
		or op == VOP_FORGPREP
		or op == VOP_FORGPREP_INEXT
		or op == VOP_FORGPREP_NEXT
		or op == VOP_FORGLOOP
	then
		out[a] = true
		out[a + 1] = true
		out[a + 2] = true
		return true
	elseif op == VOP_SETLIST then
		out[a] = true
		if c == 0 then
			for r = b, maxstack do
				out[r] = true
			end
		elseif c > 1 then
			for r = b, b + c - 2 do
				out[r] = true
			end
		end
		return true
	elseif op == VOP_ADDK_FORNLOOP then
		out[b] = true
		out[c] = true
		out[c + 1] = true
		out[c + 2] = true
		return true
	elseif op == VOP_ADD_FORNLOOP then
		local fa = pdata.auxVal[pc]
		out[b] = true
		out[c] = true
		out[fa] = true
		out[fa + 1] = true
		out[fa + 2] = true
		return true
	elseif op == VOP_GETTABLE_JUMPIFCMP then
		out[b] = true
		out[c] = true
		out[bit32.band(pdata.auxVal[pc], 511)] = true
		return true
	elseif op == VOP_CONCAT then
		for r = b, c do
			out[r] = true
		end
		return true
	elseif op == VOP_FASTCALL2 or op == VOP_FASTCALL2K then
		out[b] = true
		if op == VOP_FASTCALL2 then
			out[c] = true
		end
		return true
	elseif op == VOP_FASTCALL3 then
		out[b] = true
		out[c] = true
		out[pdata.argB[pc + 1]] = true
		return true
	elseif op == VOP_CALL then
		if b == 0 then
			for r = a, maxstack do
				out[r] = true
			end
		else
			for r = a, a + b - 1 do
				out[r] = true
			end
		end
		return true
	elseif op == VOP_GETIMPORT_CALL or op == VOP_GETTABLEKS_CALL or op == VOP_NAMECALL_CALL then
		if op ~= VOP_GETIMPORT_CALL then
			out[b] = true
		end
		local callB = pdata.argB[pc + 2]
		if callB == 0 then
			for r = a, maxstack do
				out[r] = true
			end
		else
			for r = a, a + callB - 1 do
				out[r] = true
			end
		end
		return true
	elseif op == VOP_FASTPCALL then
		if a ~= 0 then
			return false
		end
		local ra = pdata.auxVal[pc]
		if b == 0 then
			for r = ra, maxstack do
				out[r] = true
			end
		else
			for r = ra, ra + b - 1 do
				out[r] = true
			end
		end
		return true
	elseif op == VOP_RETURN then
		if b == 0 then
			for r = a, maxstack do
				out[r] = true
			end
		elseif b > 1 then
			for r = a, a + b - 2 do
				out[r] = true
			end
		end
		return true
	end
	return false
end

-- Conservative liveness & dead-NEWCLOSURE analysis for a proto.
-- Returns (readRegs?, deadNewClosures, hasLiveRefCapture).
local function analyzeProtoLiveness(
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto,
	insnPcs: { number }
): ({ [number]: boolean }?, { [number]: boolean }, boolean)
	local maxstack = proto.maxstacksize
	local protos = ctx.protos
	local readRegs: { [number]: boolean } = {}
	for _, pc in insnPcs do
		if not markInsnReads(pdata, protos, pc, maxstack, readRegs, false) then
			return nil, EMPTY_BOOL_MAP, true
		end
	end
	local allowDeadClosure = ctx.maxMemoryBytes == nil and not ctx.hasDebugHooks
	local liveClosures: { [number]: boolean } = {}
	local deadClosures: { [number]: boolean } = {}
	local hasLiveRef = false
	local ops, argA, argB, argD = pdata.ops, pdata.argA, pdata.argB, pdata.argD
	-- Fixed-point closure liveness so chained closures (C2 capturing C1) mark transitive captures live.
	local changed = true
	while changed do
		changed = false
		for _, pc in insnPcs do
			if ops[pc] == VOP_NEWCLOSURE and not liveClosures[pc] then
				local dst = argA[pc]
				if not allowDeadClosure or readRegs[dst] then
					liveClosures[pc] = true
					changed = true
					local childProto = protos[argD[pc] + 1]
					local nups = if childProto ~= nil then childProto.nups else 0
					for ui = 1, nups do
						local capType = argA[pc + ui]
						local reg = argB[pc + ui]
						if capType == LCT_REF then
							hasLiveRef = true
							readRegs[reg] = true
						elseif capType == LCT_VAL then
							readRegs[reg] = true
						end
					end
				end
			end
		end
	end
	for _, pc in insnPcs do
		if ops[pc] == VOP_NEWCLOSURE and not liveClosures[pc] then
			deadClosures[pc] = true
		end
	end
	return readRegs, deadClosures, hasLiveRef
end

local function computeOutsideReads(
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto,
	insnPcs: { number },
	startIdx: number,
	endIdx: number
): { [number]: boolean }?
	local outsideReads: { [number]: boolean } = {}
	local maxstack = proto.maxstacksize
	local protos = ctx.protos
	for i = 1, #insnPcs do
		if i < startIdx or i > endIdx then
			if not markInsnReads(pdata, protos, insnPcs[i], maxstack, outsideReads, true) then
				return nil
			end
		end
	end
	return outsideReads
end

-- Scan entire proto (1..clen) for registers captured by reference (CAPTURE LCT_REF),
-- excluding provably dead NEWCLOSURE sites whose destination register is never read.
local function scanCapturedRefRegs(
	proto: Proto,
	protos: { Proto },
	deadClosures: { [number]: boolean }
): { [number]: boolean }
	if #protos <= 1 then
		return EMPTY_BOOL_MAP
	end
	local captured: { [number]: boolean } = {}
	local pcode, clen = proto.code, #proto.code
	local ci = 1
	while ci <= clen do
		local insn = pcode[ci]
		local op = bit32.band(insn, 0xff)
		if op == LOP_NEWCLOSURE or op == LOP_DUPCLOSURE then
			local dRaw = bit32.rshift(insn, 16)
			if dRaw >= 32768 then
				dRaw -= 65536
			end
			local childFid = if op == LOP_DUPCLOSURE then proto.kValues[dRaw + 1] else proto.p[dRaw + 1]
			local nups = protos[childFid + 1].nups
			if not deadClosures[ci] then
				for ui = 1, nups do
					local capInsn = pcode[ci + ui]
					local capType = bit32.band(bit32.rshift(capInsn, 8), 0xff)
					if capType == LCT_REF then
						local reg = bit32.band(bit32.rshift(capInsn, 16), 0xff) + 1
						captured[reg] = true
					end
				end
			end
			ci += 1 + nups
		else
			ci += OP_LENGTHS[op] or 1
		end
	end
	return captured
end

-- Compute remaining numeric-for iterations (inclusive of current idx).
local function calcFornIters(idx: number, lim: number, step: number): number
	if step > 0 then
		if idx > lim then
			return 0
		end
		return mathFloor((lim - idx) / step) + 1
	elseif step < 0 then
		if lim > idx then
			return 0
		end
		return mathFloor((idx - lim) / -step) + 1
	end
	return 0
end

-- Reload guarded budget before executing a chunk of `bodyCost`-sized loop iterations.
-- Theorem 3.1 invariant: returns `maxChunk = floor((thr - ic) / bodyCost) >= 1` ONLY after
-- confirming budget is available; if `maxChunk <= 0`, calls `reloadBudget` immediately so
-- executed instructions NEVER overshoot `instructionLimit`.
local function computeSafeChunk(
	ctx: ModuleContext,
	ts: ThreadState,
	headerPc: number,
	bodyCost: number,
	remIters: number
): number
	local ic, thr = ts.ic, ts.thr
	local avail = thr - ic
	if avail < bodyCost then
		local nic, nthr = getGuarded().reloadBudget(ctx, ts, ts.depth, headerPc, ic + bodyCost, true)
		-- reloadBudget charged `bodyCost` for the upcoming iteration if it didn't abort;
		-- revert that speculative charge before computing the exact chunk!
		ic, thr = nic - bodyCost, nthr
		ts.ic, ts.thr = ic, thr
		avail = thr - ic
		if avail < bodyCost then
			return 1
		end
	end
	local maxChunk = mathFloor(avail / bodyCost)
	if maxChunk < 1 then
		maxChunk = 1
	end
	return if remIters < maxChunk then remIters else maxChunk
end

-- =========================================================================
-- Micro-Op Body Compilation for General Straight-Line Pure Loops
-- =========================================================================

-- Micro-op tags for general pure loop body execution inside host loops
local MOP_MOVE = 1
local MOP_LOADN = 2
local MOP_LOADK = 3
local MOP_ADDK = 4
local MOP_SUBK = 5
local MOP_MULK = 6
local MOP_MODK = 7
local MOP_ADD = 8
local MOP_SUB = 9
local MOP_MUL = 10
local MOP_MOD = 11
local MOP_AFFINE_K = 12
local MOP_FC1_NUM = 13
local MOP_FC2_NUM = 14
local MOP_FC2K_NUM = 15
local MOP_FC1_TOSTR = 16
local MOP_FC1_STRLEN = 17
local MOP_FC1_STRBYTE = 18
local MOP_FC2K_STRBYTE = 19
local MOP_FC3_STRSUB = 20
local MOP_FC1_SELECT = 21
local MOP_CONCAT2 = 22
local MOP_CONCAT3 = 23
local MOP_LEN = 24
local MOP_ORK = 25
local MOP_GETTKS_HOIST = 26
local MOP_SETTKS_HOIST = 27
local MOP_SETTABLE_HOIST = 28

type MicroStep = {
	tag: number,
	pc: number,
	a: number,
	b: number,
	c: number,
	d: number,
	k: any,
	fn: any,
}

-- Check if a single-block sequence of insns `[startIdx .. endIdx]` (excluding tail FORNLOOP/FORGLOOP)
-- can be lowered into pure MicroSteps.
local function extractPureMicroSteps(
	ctx: ModuleContext,
	pdata: PredecodedProto,
	insnPcs: { number },
	startIdx: number,
	endIdx: number,
	jumpTargets: { [number]: boolean },
	capturedRefRegs: { [number]: boolean },
	deadClosures: { [number]: boolean },
	hasLiveRef: boolean
): ({ MicroStep }?, number, number?)
	local ops, argA, argB, argC, argD, auxVal = pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
	local fcInfo = pdata.fcInfo
	local safeenv, safeMask = ctx.safeenv, ctx.safeRootsMask
	local hasWriteLimits = ctx.hasWriteLimits
	local maxStr, maxMem = ctx.maxStringLength, ctx.maxMemoryBytes
	local steps: { MicroStep } = {}
	local bodyCost = 0
	local hoistedTableReg: number? = nil
	local idx = startIdx

	while idx <= endIdx do
		local pc = insnPcs[idx]
		if idx > startIdx and jumpTargets[pc] then
			return nil, 0, nil
		end
		local op, a = ops[pc], argA[pc]
		if capturedRefRegs[a] then
			return nil, 0, nil
		end

		if (op == VOP_NEWCLOSURE and deadClosures[pc]) or (op == VOP_CLOSEUPVALS and not hasLiveRef) then
			-- Provably dead local closure or no-op CLOSEUPVALS (no live open-upvalue captures in proto)
			bodyCost += 1
		elseif op == VOP_MOVE then
			steps[#steps + 1] = { tag = MOP_MOVE, pc = pc, a = a, b = argB[pc], c = 0, d = 0, k = nil, fn = nil }
			bodyCost += 1
		elseif op == VOP_LOADN then
			steps[#steps + 1] = { tag = MOP_LOADN, pc = pc, a = a, b = 0, c = 0, d = argD[pc], k = nil, fn = nil }
			bodyCost += 1
		elseif op == VOP_LOADK then
			steps[#steps + 1] = { tag = MOP_LOADK, pc = pc, a = a, b = 0, c = 0, d = 0, k = auxVal[pc], fn = nil }
			bodyCost += 1
		elseif op == VOP_ADDK or op == VOP_SUBK or op == VOP_MULK or op == VOP_MODK then
			if type(auxVal[pc]) ~= "number" then
				return nil, 0, nil
			end
			local tag = if op == VOP_ADDK
				then MOP_ADDK
				elseif op == VOP_SUBK then MOP_SUBK
				elseif op == VOP_MULK then MOP_MULK
				else MOP_MODK
			steps[#steps + 1] = { tag = tag, pc = pc, a = a, b = argB[pc], c = 0, d = 0, k = auxVal[pc], fn = nil }
			bodyCost += 1
		elseif op == VOP_ADD or op == VOP_SUB or op == VOP_MUL or op == VOP_MOD then
			local tag = if op == VOP_ADD
				then MOP_ADD
				elseif op == VOP_SUB then MOP_SUB
				elseif op == VOP_MUL then MOP_MUL
				else MOP_MOD
			steps[#steps + 1] = { tag = tag, pc = pc, a = a, b = argB[pc], c = argC[pc], d = 0, k = nil, fn = nil }
			bodyCost += 1
		elseif op == VOP_AFFINE_K then
			local c = argC[pc]
			steps[#steps + 1] = {
				tag = MOP_AFFINE_K,
				pc = pc,
				a = a,
				b = argB[pc],
				c = bit32.rshift(c, 1),
				d = bit32.band(c, 1),
				k = auxVal[pc],
				fn = argD[pc],
			}
			bodyCost += 2
		elseif op == VOP_ORK then
			steps[#steps + 1] = { tag = MOP_ORK, pc = pc, a = a, b = argB[pc], c = 0, d = 0, k = auxVal[pc], fn = nil }
			bodyCost += 1
		elseif op == VOP_LENGTH then
			steps[#steps + 1] = { tag = MOP_LEN, pc = pc, a = a, b = argB[pc], c = 0, d = 0, k = nil, fn = nil }
			bodyCost += 1
		elseif op == VOP_CONCAT and maxStr == nil and maxMem == nil then
			local b, c = argB[pc], argC[pc]
			if c == b + 1 then
				steps[#steps + 1] = { tag = MOP_CONCAT2, pc = pc, a = a, b = b, c = c, d = 0, k = nil, fn = nil }
				bodyCost += 1
			elseif c == b + 2 then
				steps[#steps + 1] = { tag = MOP_CONCAT3, pc = pc, a = a, b = b, c = c, d = b + 1, k = nil, fn = nil }
				bodyCost += 1
			else
				return nil, 0, nil
			end
		elseif op == VOP_GETTABLEKS then
			local b = argB[pc]
			if hoistedTableReg == nil then
				hoistedTableReg = b
			elseif hoistedTableReg ~= b then
				return nil, 0, nil
			end
			steps[#steps + 1] =
				{ tag = MOP_GETTKS_HOIST, pc = pc, a = a, b = b, c = 0, d = 0, k = auxVal[pc], fn = nil }
			bodyCost += 1
		elseif op == VOP_SETTABLEKS and not hasWriteLimits and argC[pc] == 0 then
			local b = argB[pc]
			if hoistedTableReg == nil then
				hoistedTableReg = b
			elseif hoistedTableReg ~= b then
				return nil, 0, nil
			end
			steps[#steps + 1] =
				{ tag = MOP_SETTKS_HOIST, pc = pc, a = a, b = b, c = 0, d = 0, k = auxVal[pc], fn = nil }
			bodyCost += 1
		elseif op == VOP_SETTABLE and not hasWriteLimits then
			local b = argB[pc]
			if hoistedTableReg == nil then
				hoistedTableReg = b
			elseif hoistedTableReg ~= b then
				return nil, 0, nil
			end
			steps[#steps + 1] =
				{ tag = MOP_SETTABLE_HOIST, pc = pc, a = a, b = b, c = argC[pc], d = 0, k = nil, fn = nil }
			bodyCost += 1
		elseif (op >= VOP_FASTCALL1 and op <= VOP_FASTCALL3) and safeenv and fcInfo ~= nil then
			local fc = fcInfo[pc]
			if fc == nil or fc.callNresults ~= 1 or not (fc.rootBit == 0 or bit32.btest(safeMask, fc.rootBit)) then
				return nil, 0, nil
			end
			local bfid, ra, callB, afterCallPc = fc.bfid, fc.ra, fc.callB, fc.afterCallPc
			if capturedRefRegs[ra] then
				return nil, 0, nil
			end
			local added = false
			if op == VOP_FASTCALL1 and callB == 2 then
				local ufn = PURE_UNARY_NUM_FNS[bfid]
				if ufn ~= nil then
					steps[#steps + 1] =
						{ tag = MOP_FC1_NUM, pc = pc, a = ra, b = argB[pc], c = 0, d = 0, k = nil, fn = ufn }
					added = true
				elseif bfid == LBF_TOSTRING and maxStr == nil and maxMem == nil then
					steps[#steps + 1] =
						{ tag = MOP_FC1_TOSTR, pc = pc, a = ra, b = argB[pc], c = 0, d = 0, k = nil, fn = nil }
					added = true
				elseif bfid == LBF_STRING_LEN then
					steps[#steps + 1] =
						{ tag = MOP_FC1_STRLEN, pc = pc, a = ra, b = argB[pc], c = 0, d = 0, k = nil, fn = nil }
					added = true
				elseif bfid == LBF_STRING_BYTE then
					steps[#steps + 1] =
						{ tag = MOP_FC1_STRBYTE, pc = pc, a = ra, b = argB[pc], c = 0, d = 0, k = nil, fn = nil }
					added = true
				end
			elseif op == VOP_FASTCALL1 and bfid == LBF_SELECT_VARARG and callB == 0 then
				steps[#steps + 1] =
					{ tag = MOP_FC1_SELECT, pc = pc, a = ra, b = argB[pc], c = 0, d = 0, k = nil, fn = nil }
				added = true
			elseif (op == VOP_FASTCALL2 or op == VOP_FASTCALL2K) and callB == 3 then
				local isK = op == VOP_FASTCALL2K
				local bfn = PURE_BINARY_NUM_FNS[bfid]
				if bfn ~= nil then
					if isK then
						if type(auxVal[pc]) ~= "number" then
							return nil, 0, nil
						end
						steps[#steps + 1] = {
							tag = MOP_FC2K_NUM,
							pc = pc,
							a = ra,
							b = argB[pc],
							c = 0,
							d = 0,
							k = auxVal[pc],
							fn = bfn,
						}
					else
						steps[#steps + 1] =
							{ tag = MOP_FC2_NUM, pc = pc, a = ra, b = argB[pc], c = argC[pc], d = 0, k = nil, fn = bfn }
					end
					added = true
				elseif bfid == LBF_STRING_BYTE and isK then
					if type(auxVal[pc]) ~= "number" then
						return nil, 0, nil
					end
					steps[#steps + 1] = {
						tag = MOP_FC2K_STRBYTE,
						pc = pc,
						a = ra,
						b = argB[pc],
						c = 0,
						d = 0,
						k = auxVal[pc],
						fn = nil,
					}
					added = true
				end
			elseif op == VOP_FASTCALL3 and callB == 4 and bfid == LBF_STRING_SUB and maxMem == nil then
				steps[#steps + 1] = {
					tag = MOP_FC3_STRSUB,
					pc = pc,
					a = ra,
					b = argB[pc],
					c = argC[pc],
					d = argB[pc + 1],
					k = nil,
					fn = nil,
				}
				added = true
			end
			if not added then
				return nil, 0, nil
			end
			bodyCost += 1
			-- Skip the fallback instructions between `pc` and `afterCallPc`!
			local nextIdx = idx + 1
			while nextIdx <= endIdx and insnPcs[nextIdx] < afterCallPc do
				nextIdx += 1
			end
			if nextIdx <= endIdx and insnPcs[nextIdx] ~= afterCallPc then
				return nil, 0, nil
			elseif nextIdx > endIdx and afterCallPc > insnPcs[endIdx] then
				-- Fastcall jumps straight to the tail loop instruction!
				return steps, bodyCost, hoistedTableReg
			end
			idx = nextIdx
			continue
		else
			return nil, 0, nil
		end
		idx += 1
	end

	-- Ensure hoisted table register is never overwritten inside the body
	if hoistedTableReg ~= nil then
		for _, s in steps do
			if s.tag ~= MOP_SETTKS_HOIST and s.tag ~= MOP_SETTABLE_HOIST and s.a == hoistedTableReg then
				return nil, 0, nil
			end
		end
	end
	return steps, bodyCost, hoistedTableReg
end

-- =========================================================================
-- Specialized Zero-Call Inline Host-Loop Kernels (General Shapes)
-- =========================================================================

-- Compile a single-step closure for a pure MicroStep (returns 0 on success, or failPc on bailout).
-- Even better: compile 2-4 MicroSteps into fused pure step functions, OR compile specialized
-- 0-call inline host loops for the highest-frequency general loop shapes!

-- =========================================================================
-- General Pure Expression-DAG Compiler (Numeric Trees & Shared-String CSE)
-- Compiles any pure accumulator loop `acc += DAG(i)` whose intermediate
-- registers are dead after the loop into a zero-dispatch host loop!
-- =========================================================================

type DagNode = {
	kind: string, -- "idx" | "num" | "str" | "fc1" | "fc2" | "binop" | "tostr" | "concat2" | "concat3" | "len" | "strbyte" | "strsub" | "ork"
	val: any,
	fn: any,
	op: string?,
	a: DagNode?,
	b: DagNode?,
	c: DagNode?,
	uses: number,
}

local function compileNumDagNode(node: DagNode): ((number) -> number)?
	local k = node.kind
	if k == "idx" then
		return function(v: number): number
			return v
		end
	elseif k == "num" then
		local cVal: number = node.val
		return function(_v: number): number
			return cVal
		end
	elseif k == "fc1" then
		local f = node.fn
		local a = node.a :: DagNode
		-- Collapse common chains: u1(v), u2(u1(v)), u3(u2(u1(v)) * k), u(expr * k)
		if a.kind == "idx" then
			return f
		elseif a.kind == "fc1" and (a.a :: DagNode).kind == "idx" then
			local g = a.fn
			return function(v: number): number
				return f(g(v))
			end
		elseif a.kind == "binop" and a.op == "*" and (a.b :: DagNode).kind == "num" then
			local mult: number = (a.b :: DagNode).val
			local inner = a.a :: DagNode
			if
				inner.kind == "fc1"
				and (inner.a :: DagNode).kind == "fc1"
				and ((inner.a :: DagNode).a :: DagNode).kind == "idx"
			then
				local g, h = inner.fn, (inner.a :: DagNode).fn
				return function(v: number): number
					return f(g(h(v)) * mult)
				end
			end
			local innerFn = compileNumDagNode(inner)
			if innerFn ~= nil then
				return function(v: number): number
					return f(innerFn(v) * mult)
				end
			end
		end
		local af = compileNumDagNode(a)
		if af == nil then
			return nil
		end
		return function(v: number): number
			return f(af(v))
		end
	elseif k == "fc2" then
		local f = node.fn
		local a, b = node.a :: DagNode, node.b :: DagNode
		if b.kind == "num" then
			local kb: number = b.val
			if a.kind == "idx" then
				return function(v: number): number
					return f(v, kb)
				end
			elseif
				a.kind == "binop"
				and a.op == "%"
				and (a.a :: DagNode).kind == "idx"
				and (a.b :: DagNode).kind == "num"
			then
				local modK: number = (a.b :: DagNode).val
				return function(v: number): number
					return f(v % modK, kb)
				end
			end
			local af = compileNumDagNode(a)
			if af == nil then
				return nil
			end
			return function(v: number): number
				return f(af(v), kb)
			end
		end
		local af, bf = compileNumDagNode(a), compileNumDagNode(b)
		if af == nil or bf == nil then
			return nil
		end
		return function(v: number): number
			return f(af(v), bf(v))
		end
	elseif k == "binop" then
		local op = node.op
		local a, b = node.a :: DagNode, node.b :: DagNode
		-- Flatten common linear index sums into a single closure while preserving exact
		-- IEEE-754 evaluation order (no floating-point reassociation).
		if op == "+" then
			if
				a.kind == "binop"
				and a.op == "+"
				and (a.a :: DagNode).kind == "idx"
				and (a.b :: DagNode).kind == "num"
			then
				local k1: number = (a.b :: DagNode).val
				if b.kind == "num" then
					local k2: number = b.val
					return function(v: number): number
						return (v + k1) + k2
					end
				elseif b.kind == "binop" and b.op == "+" then
					local ba, bb = b.a :: DagNode, b.b :: DagNode
					if ba.kind == "idx" and bb.kind == "num" then
						local k2: number = bb.val
						return function(v: number): number
							return (v + k1) + (v + k2)
						end
					elseif
						ba.kind == "binop"
						and ba.op == "+"
						and (ba.a :: DagNode).kind == "idx"
						and (ba.b :: DagNode).kind == "num"
						and bb.kind == "num"
					then
						local k2: number, k3: number = (ba.b :: DagNode).val, bb.val
						return function(v: number): number
							return (v + k1) + ((v + k2) + k3)
						end
					end
				end
			end
		end
		if a.kind == "idx" and b.kind == "num" then
			local kb: number = b.val
			if op == "+" then
				return function(v: number): number
					return v + kb
				end
			elseif op == "-" then
				return function(v: number): number
					return v - kb
				end
			elseif op == "*" then
				return function(v: number): number
					return v * kb
				end
			elseif op == "%" then
				return function(v: number): number
					return v % kb
				end
			end
		end
		local af, bf = compileNumDagNode(a), compileNumDagNode(b)
		if af == nil or bf == nil then
			return nil
		end
		if op == "+" then
			return function(v: number): number
				return af(v) + bf(v)
			end
		elseif op == "-" then
			return function(v: number): number
				return af(v) - bf(v)
			end
		elseif op == "*" then
			return function(v: number): number
				return af(v) * bf(v)
			end
		elseif op == "%" then
			return function(v: number): number
				return af(v) % bf(v)
			end
		end
	end
	return nil
end

local function tryCompilePureDagForn(
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto,
	insnPcs: { number },
	startIdx: number,
	tailIdx: number,
	steps: { MicroStep },
	tailOp: number,
	tailPc: number,
	headerPc: number,
	fa: number,
	bodyCost: number,
	opsByPc: { [number]: Operation },
	exitCont: Operation
): Operation?
	local nSteps = #steps
	if nSteps < 1 or nSteps > 24 then
		return nil
	end
	local argA, argB, argC = pdata.argA, pdata.argB, pdata.argC
	local fa1, fa2 = fa + 1, fa + 2

	-- Determine accumulator register and the final expression step count
	local accReg = 0
	local exprReg = 0
	local exprEndStep = nSteps
	if tailOp == VOP_ADD_FORNLOOP and argA[tailPc] == argB[tailPc] then
		accReg = argA[tailPc]
		exprReg = argC[tailPc]
	elseif tailOp == VOP_FORNLOOP and steps[nSteps].tag == MOP_ADD and steps[nSteps].a == steps[nSteps].b then
		accReg = steps[nSteps].a
		exprReg = steps[nSteps].c
		exprEndStep = nSteps - 1
	else
		return nil
	end
	if exprEndStep < 1 or accReg == fa or accReg == fa1 or accReg == fa2 then
		return nil
	end

	-- Verify NO intermediate register written inside the loop (other than accReg/fa2) is read outside [startIdx..tailIdx]!
	local outsideReads = computeOutsideReads(ctx, proto, pdata, insnPcs, startIdx, tailIdx)
	if outsideReads == nil then
		return nil
	end
	for si = 1, exprEndStep do
		local dst = steps[si].a
		if dst == accReg or dst == fa or dst == fa1 or dst == fa2 or outsideReads[dst] then
			return nil
		end
	end

	-- Build symbolic DAG over `fa2` (IDX) and constants!
	local function mkDagNode(
		kind: string,
		val: any,
		fn: any,
		op: string?,
		a: DagNode?,
		b: DagNode?,
		c: DagNode?
	): DagNode
		return { kind = kind, val = val, fn = fn, op = op, a = a, b = b, c = c, uses = 0 }
	end
	local idxNode = mkDagNode("idx", nil, nil, nil, nil, nil, nil)
	local envReg: { [number]: DagNode } = { [fa2] = idxNode }
	local strCseNode: DagNode? = nil
	local strCseCount = 0

	for si = 1, exprEndStep do
		local st = steps[si]
		local tg = st.tag
		local node: DagNode? = nil
		if tg == MOP_MOVE then
			node = envReg[st.b]
		elseif tg == MOP_LOADN then
			node = mkDagNode("num", st.d, nil, nil, nil, nil, nil)
		elseif tg == MOP_LOADK then
			if type(st.k) == "number" then
				node = mkDagNode("num", st.k, nil, nil, nil, nil, nil)
			elseif type(st.k) == "string" then
				node = mkDagNode("str", st.k, nil, nil, nil, nil, nil)
			end
		elseif tg == MOP_ADDK or tg == MOP_SUBK or tg == MOP_MULK or tg == MOP_MODK then
			local a = envReg[st.b]
			if a ~= nil and type(st.k) == "number" then
				local opStr = if tg == MOP_ADDK
					then "+"
					elseif tg == MOP_SUBK then "-"
					elseif tg == MOP_MULK then "*"
					else "%"
				local kNode = mkDagNode("num", st.k, nil, nil, nil, nil, nil)
				node = mkDagNode("binop", nil, nil, opStr, a, kNode, nil)
			end
		elseif tg == MOP_ADD or tg == MOP_SUB or tg == MOP_MUL or tg == MOP_MOD then
			local a, b = envReg[st.b], envReg[st.c]
			if a ~= nil and b ~= nil then
				local opStr = if tg == MOP_ADD
					then "+"
					elseif tg == MOP_SUB then "-"
					elseif tg == MOP_MUL then "*"
					else "%"
				a.uses += 1
				b.uses += 1
				node = mkDagNode("binop", nil, nil, opStr, a, b, nil)
			end
		elseif tg == MOP_FC1_NUM then
			local a = envReg[st.b]
			if a ~= nil then
				a.uses += 1
				node = mkDagNode("fc1", nil, st.fn, nil, a, nil, nil)
			end
		elseif tg == MOP_FC2K_NUM then
			local a = envReg[st.b]
			if a ~= nil and type(st.k) == "number" then
				a.uses += 1
				local kNode = mkDagNode("num", st.k, nil, nil, nil, nil, nil)
				node = mkDagNode("fc2", nil, st.fn, nil, a, kNode, nil)
			end
		elseif tg == MOP_FC2_NUM then
			local a, b = envReg[st.b], envReg[st.c]
			if a ~= nil and b ~= nil then
				a.uses += 1
				b.uses += 1
				node = mkDagNode("fc2", nil, st.fn, nil, a, b, nil)
			end
		elseif tg == MOP_FC1_TOSTR then
			local a = envReg[st.b]
			if a ~= nil then
				a.uses += 1
				node = mkDagNode("tostr", nil, nil, nil, a, nil, nil)
			end
		elseif tg == MOP_CONCAT2 then
			local a, b = envReg[st.b], envReg[st.c]
			if a ~= nil and b ~= nil then
				local cNode = mkDagNode("concat2", nil, nil, nil, a, b, nil)
				node = cNode
				strCseNode = cNode
				strCseCount += 1
			end
		elseif tg == MOP_CONCAT3 then
			local a, b, c = envReg[st.b], envReg[st.d], envReg[st.c]
			if a ~= nil and b ~= nil and c ~= nil then
				local cNode = mkDagNode("concat3", nil, nil, nil, a, b, c)
				node = cNode
				strCseNode = cNode
				strCseCount += 1
			end
		elseif tg == MOP_LEN or tg == MOP_FC1_STRLEN then
			local a = envReg[st.b]
			if a ~= nil then
				a.uses += 1
				node = mkDagNode("len", nil, nil, nil, a, nil, nil)
			end
		elseif tg == MOP_FC2K_STRBYTE then
			local a = envReg[st.b]
			if a ~= nil and type(st.k) == "number" then
				a.uses += 1
				node = mkDagNode("strbyte", st.k, nil, nil, a, nil, nil)
			end
		elseif tg == MOP_FC3_STRSUB then
			local a, b, c = envReg[st.b], envReg[st.c], envReg[st.d]
			if a ~= nil and b ~= nil and c ~= nil and b.kind == "num" and c.kind == "num" then
				a.uses += 1
				node = mkDagNode("strsub", b.val, c.val, nil, a, nil, nil)
			end
		elseif tg == MOP_ORK then
			local a = envReg[st.b]
			if a ~= nil and type(st.k) == "number" then
				a.uses += 1
				node = mkDagNode("ork", st.k, nil, nil, a, nil, nil)
			end
		end
		if node == nil then
			return nil
		end
		envReg[st.a] = node
	end

	local root = envReg[exprReg]
	if root == nil then
		return nil
	end
	local hasLimits = ctx.hasLimits
	local bailOp = opsByPc[headerPc]

	-- Mode 1: Pure Numeric DAG (`strCseCount == 0`)
	if strCseCount == 0 then
		-- Fast path: if root is `L + R`, inline `acc += lf(v) + rf(v)` to save 1 closure call per iteration!
		if root.kind == "binop" and root.op == "+" then
			local lf = compileNumDagNode(root.a :: DagNode)
			local rf = compileNumDagNode(root.b :: DagNode)
			if lf ~= nil and rf ~= nil then
				if not hasLimits then
					return function(stack: Stack): any
						local acc = stack[accReg]
						local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
						if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
							return bailOp
						end
						for v = idx, lim, step do
							acc += lf(v) + rf(v)
						end
						stack[accReg] = acc
						stack[fa2] = idx + calcFornIters(idx, lim, step) * step
						return exitCont
					end
				end
				return function(stack: Stack, ts: ThreadState): any
					local acc = stack[accReg]
					local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
					if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
						return bailOp
					end
					local rem = calcFornIters(idx, lim, step)
					while rem > 0 do
						local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
						local endIdx = idx + (chunk - 1) * step
						for v = idx, endIdx, step do
							acc += lf(v) + rf(v)
						end
						idx += chunk * step
						rem -= chunk
						ts.ic += chunk * bodyCost
						stack[accReg], stack[fa2] = acc, idx
					end
					return exitCont
				end
			end
		end
		local evalFn = compileNumDagNode(root)
		if evalFn ~= nil then
			if not hasLimits then
				return function(stack: Stack): any
					local acc = stack[accReg]
					local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
					if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
						return bailOp
					end
					for v = idx, lim, step do
						acc += evalFn(v)
					end
					stack[accReg] = acc
					stack[fa2] = idx + calcFornIters(idx, lim, step) * step
					return exitCont
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local acc = stack[accReg]
				local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
				if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
					return bailOp
				end
				local rem = calcFornIters(idx, lim, step)
				while rem > 0 do
					local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
					local endIdx = idx + (chunk - 1) * step
					for v = idx, endIdx, step do
						acc += evalFn(v)
					end
					idx += chunk * step
					rem -= chunk
					ts.ic += chunk * bodyCost
					stack[accReg], stack[fa2] = acc, idx
				end
				return exitCont
			end
		end
		return nil
	end

	-- Mode 2: Shared-String CSE DAG (`strCseCount == 1`, `acc += sum of pure inspections of s`)
	if strCseCount == 1 and strCseNode ~= nil then
		local sn = strCseNode :: DagNode
		local toStr, strByte, strSub = tostring, string.byte, string.sub
		local makeStr: ((number) -> string)? = nil
		if
			sn.kind == "concat3"
			and (sn.a :: DagNode).kind == "str"
			and (sn.b :: DagNode).kind == "tostr"
			and ((sn.b :: DagNode).a :: DagNode).kind == "idx"
			and (sn.c :: DagNode).kind == "str"
		then
			local kPre: string, kSuf: string = (sn.a :: DagNode).val, (sn.c :: DagNode).val
			makeStr = function(v: number): string
				return kPre .. toStr(v) .. kSuf
			end
		elseif
			sn.kind == "concat2"
			and (sn.a :: DagNode).kind == "str"
			and (sn.b :: DagNode).kind == "tostr"
			and ((sn.b :: DagNode).a :: DagNode).kind == "idx"
		then
			local kPre: string = (sn.a :: DagNode).val
			makeStr = function(v: number): string
				return kPre .. toStr(v)
			end
		end
		if makeStr ~= nil then
			-- Flatten additive terms over `sn`
			local terms: { DagNode } = {}
			local function collectTerms(n: DagNode)
				if n.kind == "binop" and n.op == "+" then
					collectTerms(n.a :: DagNode)
					collectTerms(n.b :: DagNode)
				else
					terms[#terms + 1] = n
				end
			end
			collectTerms(root)
			local termFns: { (string) -> number } = {}
			local allTermsOk = #terms >= 1 and #terms <= 6
			if allTermsOk then
				for _, t in terms do
					if t.kind == "len" and t.a == sn then
						termFns[#termFns + 1] = function(s: string): number
							return #s
						end
					elseif t.kind == "ork" and (t.a :: DagNode).kind == "strbyte" and (t.a :: DagNode).a == sn then
						local bPos: number, orK: number = (t.a :: DagNode).val, t.val
						termFns[#termFns + 1] = function(s: string): number
							return strByte(s, bPos) or orK
						end
					elseif t.kind == "len" and (t.a :: DagNode).kind == "strsub" and (t.a :: DagNode).a == sn then
						local lo: number, hi: number = (t.a :: DagNode).val, (t.a :: DagNode).fn
						termFns[#termFns + 1] = function(s: string): number
							return #strSub(s, lo, hi)
						end
					else
						allTermsOk = false
						break
					end
				end
			end
			if allTermsOk then
				local buildStr = makeStr :: (number) -> string
				local nTerms = #termFns
				if nTerms == 3 then
					local t1, t2, t3 = termFns[1], termFns[2], termFns[3]
					return function(stack: Stack, ts: ThreadState): any
						local acc = stack[accReg]
						local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
						if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
							return bailOp
						end
						local rem = calcFornIters(idx, lim, step)
						while rem > 0 do
							local chunk = if hasLimits then computeSafeChunk(ctx, ts, headerPc, bodyCost, rem) else rem
							local endIdx = idx + (chunk - 1) * step
							for v = idx, endIdx, step do
								local s = buildStr(v)
								acc += t1(s) + t2(s) + t3(s)
							end
							idx += chunk * step
							rem -= chunk
							if hasLimits then
								ts.ic += chunk * bodyCost
								stack[accReg], stack[fa2] = acc, idx
							end
						end
						stack[accReg], stack[fa2] = acc, idx
						return exitCont
					end
				end
				return function(stack: Stack, ts: ThreadState): any
					local acc = stack[accReg]
					local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
					if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
						return bailOp
					end
					local rem = calcFornIters(idx, lim, step)
					while rem > 0 do
						local chunk = if hasLimits then computeSafeChunk(ctx, ts, headerPc, bodyCost, rem) else rem
						local endIdx = idx + (chunk - 1) * step
						for v = idx, endIdx, step do
							local s = buildStr(v)
							for ti = 1, nTerms do
								acc += termFns[ti](s)
							end
						end
						idx += chunk * step
						rem -= chunk
						if hasLimits then
							ts.ic += chunk * bodyCost
							stack[accReg], stack[fa2] = acc, idx
						end
					end
					stack[accReg], stack[fa2] = acc, idx
					return exitCont
				end
			end
		end
	end

	return nil
end

-- Helper: try compiling a 0-call inline Numeric-For loop kernel for common pure shapes.
local function tryCompileSpecializedForn(
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto,
	env: { [any]: any },
	insnPcs: { number },
	startIdx: number,
	tailIdx: number,
	steps: { MicroStep },
	tailOp: number,
	tailPc: number,
	headerPc: number,
	fa: number,
	bodyCost: number,
	hoistedTableReg: number?,
	capturedRefRegs: { [number]: boolean },
	opsByPc: { [number]: Operation },
	exitCont: Operation
): Operation?
	local hasLimits = ctx.hasLimits
	local argA, argB, argC, auxVal = pdata.argA, pdata.argB, pdata.argC, pdata.auxVal
	local fa1, fa2 = fa + 1, fa + 2
	local nSteps = #steps

	-- Tail add info (if tailOp is ADD_FORNLOOP or ADDK_FORNLOOP)
	local hasTailAdd = tailOp == VOP_ADD_FORNLOOP or tailOp == VOP_ADDK_FORNLOOP
	local tailIsK = tailOp == VOP_ADDK_FORNLOOP
	local tailA = if hasTailAdd then argA[tailPc] else 0
	local tailB = if hasTailAdd then argB[tailPc] else 0
	local tailC = if tailOp == VOP_ADD_FORNLOOP then argC[tailPc] else 0
	local tailK = if tailIsK then auxVal[tailPc] else 0
	if hasTailAdd and capturedRefRegs[tailA] then
		return nil
	end

	-- SHAPE 1: `for i = a, b, s do acc += i end` (0 body steps + ADD_FORNLOOP acc, acc, idx)
	if
		nSteps == 0
		and tailOp == VOP_ADD_FORNLOOP
		and tailA == tailB
		and tailC == fa2
		and tailA ~= fa
		and tailA ~= fa1
		and tailA ~= fa2
	then
		local accReg = tailA
		local bailOp = opsByPc[tailPc]
		if not hasLimits then
			return function(stack: Stack): any
				local acc = stack[accReg]
				local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
				if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
					return bailOp
				end
				for v = idx, lim, step do
					acc += v
				end
				stack[accReg] = acc
				stack[fa2] = idx + calcFornIters(idx, lim, step) * step
				return exitCont
			end
		end
		return function(stack: Stack, ts: ThreadState): any
			local acc = stack[accReg]
			local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
			if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
				return bailOp
			end
			local rem = calcFornIters(idx, lim, step)
			while rem > 0 do
				local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
				local endIdx = idx + (chunk - 1) * step
				for v = idx, endIdx, step do
					acc += v
				end
				idx += chunk * step
				rem -= chunk
				ts.ic += chunk * bodyCost
				stack[accReg], stack[fa2] = acc, idx
			end
			return exitCont
		end
	end

	-- SHAPE 2: Affine-mod accumulator: `for i = a, b, s do acc += (i * k1 +- k2) % k3 end`
	if
		nSteps == 2
		and steps[1].tag == MOP_AFFINE_K
		and steps[1].b == fa2
		and steps[2].tag == MOP_MODK
		and steps[2].b == steps[1].a
		and tailOp == VOP_ADD_FORNLOOP
		and tailA == tailB
		and tailC == steps[2].a
		and tailA ~= steps[1].a
		and tailA ~= steps[1].c
		and tailA ~= steps[2].a
		and tailA ~= fa
		and tailA ~= fa1
		and tailA ~= fa2
		and steps[1].a ~= fa
		and steps[1].a ~= fa1
		and steps[1].a ~= fa2
		and steps[1].c ~= fa
		and steps[1].c ~= fa1
		and steps[1].c ~= fa2
		and steps[2].a ~= fa
		and steps[2].a ~= fa1
		and steps[2].a ~= fa2
	then
		local k1: number = steps[1].k
		local k2: number = steps[1].fn
		local isSub = steps[1].d ~= 0
		local k3: number = steps[2].k
		local tmp1, tmp2, tmp3 = steps[1].c, steps[1].a, steps[2].a
		local accReg = tailA
		local bailOp = opsByPc[headerPc]
		if not hasLimits then
			if isSub then
				return function(stack: Stack): any
					local acc = stack[accReg]
					local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
					if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
						return bailOp
					end
					local lastProd, lastAff, lastMod = 0, 0, 0
					local ran = false
					for v = idx, lim, step do
						local prod = v * k1
						local aff = prod - k2
						local m = aff % k3
						acc += m
						lastProd, lastAff, lastMod, ran = prod, aff, m, true
					end
					if ran then
						stack[tmp1], stack[tmp2], stack[tmp3] = lastProd, lastAff, lastMod
					end
					stack[accReg] = acc
					stack[fa2] = idx + calcFornIters(idx, lim, step) * step
					return exitCont
				end
			else
				return function(stack: Stack): any
					local acc = stack[accReg]
					local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
					if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
						return bailOp
					end
					local lastProd, lastAff, lastMod = 0, 0, 0
					local ran = false
					for v = idx, lim, step do
						local prod = v * k1
						local aff = prod + k2
						local m = aff % k3
						acc += m
						lastProd, lastAff, lastMod, ran = prod, aff, m, true
					end
					if ran then
						stack[tmp1], stack[tmp2], stack[tmp3] = lastProd, lastAff, lastMod
					end
					stack[accReg] = acc
					stack[fa2] = idx + calcFornIters(idx, lim, step) * step
					return exitCont
				end
			end
		end
		return function(stack: Stack, ts: ThreadState): any
			local acc = stack[accReg]
			local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
			if type(acc) ~= "number" or not isSafeIntForn(idx, lim, step) then
				return bailOp
			end
			local rem = calcFornIters(idx, lim, step)
			local lastProd, lastAff, lastMod = 0, 0, 0
			local ran = false
			while rem > 0 do
				local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
				local endIdx = idx + (chunk - 1) * step
				if isSub then
					for v = idx, endIdx, step do
						local prod = v * k1
						local aff = prod - k2
						local m = aff % k3
						acc += m
						lastProd, lastAff, lastMod, ran = prod, aff, m, true
					end
				else
					for v = idx, endIdx, step do
						local prod = v * k1
						local aff = prod + k2
						local m = aff % k3
						acc += m
						lastProd, lastAff, lastMod, ran = prod, aff, m, true
					end
				end
				idx += chunk * step
				rem -= chunk
				ts.ic += chunk * bodyCost
				if ran then
					stack[tmp1], stack[tmp2], stack[tmp3] = lastProd, lastAff, lastMod
				end
				stack[accReg], stack[fa2] = acc, idx
			end
			return exitCont
		end
	end

	-- SHAPE 3: Vararg select accumulator: `for i = 1, n do acc += select(i, ...) end`
	if
		nSteps == 1
		and steps[1].tag == MOP_FC1_SELECT
		and steps[1].b == fa2
		and tailOp == VOP_ADD_FORNLOOP
		and tailA == tailB
		and tailC == steps[1].a
		and tailA ~= steps[1].a
		and tailA ~= fa
		and tailA ~= fa1
		and tailA ~= fa2
		and steps[1].a ~= fa
		and steps[1].a ~= fa1
		and steps[1].a ~= fa2
	then
		local accReg, tmpReg = tailA, steps[1].a
		local bailOp = opsByPc[headerPc]
		if not hasLimits then
			return function(stack: Stack, ts: ThreadState): any
				local acc = stack[accReg]
				local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
				local d = ts.depth
				local nva, va = ts.fNvarargs[d], ts.fVarargs[d]
				if
					type(acc) ~= "number"
					or step ~= 1
					or idx < 1
					or lim > nva
					or idx ~= mathFloor(idx)
					or lim ~= mathFloor(lim)
				then
					return bailOp
				end
				for v = idx, lim do
					local elem = va[v]
					if type(elem) ~= "number" then
						stack[accReg], stack[fa2] = acc, v
						return bailOp
					end
					acc += elem
				end
				if idx <= lim then
					stack[tmpReg] = va[lim]
				end
				stack[accReg], stack[fa2] = acc, if idx <= lim then (lim + 1) else idx
				return exitCont
			end
		end
		return function(stack: Stack, ts: ThreadState): any
			local acc = stack[accReg]
			local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
			local d = ts.depth
			local nva, va = ts.fNvarargs[d], ts.fVarargs[d]
			if
				type(acc) ~= "number"
				or step ~= 1
				or idx < 1
				or lim > nva
				or idx ~= mathFloor(idx)
				or lim ~= mathFloor(lim)
			then
				return bailOp
			end
			local ran = idx <= lim
			local rem = if ran then (lim - idx + 1) else 0
			while rem > 0 do
				local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
				local endIdx = idx + chunk - 1
				for v = idx, endIdx do
					local elem = va[v]
					if type(elem) ~= "number" then
						stack[accReg], stack[fa2] = acc, v
						ts.ic += (v - idx) * bodyCost
						return bailOp
					end
					acc += elem
				end
				idx += chunk
				rem -= chunk
				ts.ic += chunk * bodyCost
				if rem > 0 then
					stack[tmpReg] = va[endIdx]
					stack[accReg], stack[fa2] = acc, idx
				end
			end
			if ran then
				stack[tmpReg] = va[lim]
			end
			stack[accReg], stack[fa2] = acc, idx
			return exitCont
		end
	end

	-- SHAPE 4: Simple table array init: `for i = 1, n do t[i] = i end`
	if
		ctx.interrupt == nil
		and nSteps == 1
		and steps[1].tag == MOP_SETTABLE_HOIST
		and steps[1].a == fa2
		and steps[1].c == fa2
		and tailOp == VOP_FORNLOOP
		and hoistedTableReg ~= nil
		and hoistedTableReg ~= fa
		and hoistedTableReg ~= fa1
		and hoistedTableReg ~= fa2
	then
		local tblReg = hoistedTableReg :: number
		local bailOp = opsByPc[headerPc]
		return function(stack: Stack, ts: ThreadState): any
			local tbl = stack[tblReg]
			local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
			if
				type(tbl) ~= "table"
				or tbl == env
				or table.isfrozen(tbl)
				or getmetatable(tbl :: any) ~= nil
				or not isSafeIntForn(idx, lim, step)
			then
				return bailOp
			end
			if not hasLimits then
				for v = idx, lim, step do
					tbl[v] = v
				end
				stack[fa2] = idx + calcFornIters(idx, lim, step) * step
				return exitCont
			end
			local rem = calcFornIters(idx, lim, step)
			while rem > 0 do
				local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
				local endIdx = idx + (chunk - 1) * step
				for v = idx, endIdx, step do
					tbl[v] = v
				end
				idx += chunk * step
				rem -= chunk
				ts.ic += chunk * bodyCost
				stack[fa2] = idx
			end
			return exitCont
		end
	end

	-- SHAPE 5: LCG table array fill: `for i = 1, n do x = (x * k1 + k2) % k3; t[i] = x end`
	if
		ctx.interrupt == nil
		and nSteps == 3
		and steps[1].tag == MOP_AFFINE_K
		and steps[2].tag == MOP_MODK
		and steps[2].b == steps[1].a
		and steps[2].a == steps[1].b
		and steps[3].tag == MOP_SETTABLE_HOIST
		and steps[3].a == steps[2].a
		and steps[3].c == fa2
		and tailOp == VOP_FORNLOOP
		and hoistedTableReg ~= nil
	then
		local xReg = steps[1].b
		local tmp1, tmp2 = steps[1].c, steps[1].a
		local tblReg = hoistedTableReg :: number
		if
			xReg ~= tblReg
			and xReg ~= fa
			and xReg ~= fa1
			and xReg ~= fa2
			and tblReg ~= fa
			and tblReg ~= fa1
			and tblReg ~= fa2
			and tmp1 ~= xReg
			and tmp1 ~= tblReg
			and tmp1 ~= fa
			and tmp1 ~= fa1
			and tmp1 ~= fa2
			and tmp2 ~= xReg
			and tmp2 ~= tblReg
			and tmp2 ~= fa
			and tmp2 ~= fa1
			and tmp2 ~= fa2
			and not capturedRefRegs[tmp1]
			and not capturedRefRegs[tmp2]
		then
			local outsideReads = computeOutsideReads(ctx, proto, pdata, insnPcs, startIdx, tailIdx)
			if outsideReads ~= nil and not outsideReads[tmp1] and not outsideReads[tmp2] then
				local k1: number, k2: number, k3: number = steps[1].k, steps[1].fn, steps[2].k
				local isSub = steps[1].d ~= 0
				local bailOp = opsByPc[headerPc]
				return function(stack: Stack, ts: ThreadState): any
					local tbl, x = stack[tblReg], stack[xReg]
					local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
					if
						type(x) ~= "number"
						or type(tbl) ~= "table"
						or tbl == env
						or table.isfrozen(tbl)
						or getmetatable(tbl :: any) ~= nil
						or not isSafeIntForn(idx, lim, step)
					then
						return bailOp
					end
					local rem = calcFornIters(idx, lim, step)
					if not hasLimits then
						for v = idx, lim, step do
							local prod = x * k1
							local aff = if isSub then prod - k2 else prod + k2
							x = aff % k3
							tbl[v] = x
						end
						stack[xReg], stack[fa2] = x, idx + rem * step
						return exitCont
					end
					while rem > 0 do
						local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
						local endIdx = idx + (chunk - 1) * step
						for v = idx, endIdx, step do
							local prod = x * k1
							local aff = if isSub then prod - k2 else prod + k2
							x = aff % k3
							tbl[v] = x
						end
						idx += chunk * step
						rem -= chunk
						ts.ic += chunk * bodyCost
						stack[xReg], stack[fa2] = x, idx
					end
					return exitCont
				end
			end
		end
	end

	-- SHAPE 6a: General Pure Expression-DAG Compiler (zero-dispatch numeric & shared-string CSE loops!)
	if hoistedTableReg == nil and nSteps >= 1 and nSteps <= 24 then
		local dagKernel = tryCompilePureDagForn(
			ctx,
			proto,
			pdata,
			insnPcs,
			startIdx,
			tailIdx,
			steps,
			tailOp,
			tailPc,
			headerPc,
			fa,
			bodyCost,
			opsByPc,
			exitCont
		)
		if dagKernel ~= nil then
			return dagKernel
		end
	end

	-- SHAPE 6b: General Pure Micro-Step Expression Loop Compiler (1..24 pure steps, hoistedTableReg == nil).
	-- Compiles ANY arbitrary straight-line numeric, math-builtin, string, and concat loop body
	-- ending in FORNLOOP / ADDK_FORNLOOP / ADD_FORNLOOP with exact per-step OSR bailout!
	if nSteps >= 1 and nSteps <= 24 and hoistedTableReg == nil then
		local validGeneral = not (hasTailAdd and (tailA == fa or tailA == fa1 or tailA == fa2))
		for _, s in steps do
			local tg = s.tag
			if
				tg == MOP_GETTKS_HOIST
				or tg == MOP_SETTKS_HOIST
				or tg == MOP_SETTABLE_HOIST
				or tg == MOP_FC1_SELECT
				or s.a == fa
				or s.a == fa1
				or s.a == fa2
				or (tg == MOP_AFFINE_K and (s.c == fa or s.c == fa1 or s.c == fa2 or capturedRefRegs[s.c]))
			then
				validGeneral = false
				break
			end
		end
		if validGeneral then
			local tags: { number } = table.create(nSteps, 0)
			local sPc: { number } = table.create(nSteps, 0)
			local sA: { number } = table.create(nSteps, 0)
			local sB: { number } = table.create(nSteps, 0)
			local sC: { number } = table.create(nSteps, 0)
			local sD: { number } = table.create(nSteps, 0)
			local sK: { any } = table.create(nSteps)
			local sFn: { any } = table.create(nSteps)
			for i = 1, nSteps do
				local st = steps[i]
				tags[i], sPc[i], sA[i], sB[i], sC[i], sD[i], sK[i], sFn[i] =
					st.tag, st.pc, st.a, st.b, st.c, st.d, st.k, st.fn
			end
			local tailKind = if tailOp == VOP_ADD_FORNLOOP then 1 elseif tailOp == VOP_ADDK_FORNLOOP then 2 else 0
			local tailBailOp = opsByPc[tailPc]
			local bailOp = opsByPc[headerPc]
			local strByte, strSub, toStr = string.byte, string.sub, tostring
			local function bailAt(ts: ThreadState, done: number, op: Operation): Operation
				if hasLimits then
					ts.ic += done * bodyCost
				end
				return op
			end
			return function(stack: Stack, ts: ThreadState): any
				local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
				if not isSafeIntForn(idx, lim, step) then
					return bailOp
				end
				local rem = calcFornIters(idx, lim, step)
				while rem > 0 do
					local chunk = if hasLimits then computeSafeChunk(ctx, ts, headerPc, bodyCost, rem) else rem
					local done = 0
					while done < chunk do
						local v = idx + done * step
						stack[fa2] = v
						for si = 1, nSteps do
							local tg = tags[si]
							if tg == MOP_FC1_NUM then
								local x = stack[sB[si]]
								if type(x) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = sFn[si](x)
							elseif tg == MOP_ADD then
								local x, y = stack[sB[si]], stack[sC[si]]
								if type(x) ~= "number" or type(y) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x + y
							elseif tg == MOP_MULK then
								local x = stack[sB[si]]
								if type(x) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x * sK[si]
							elseif tg == MOP_MODK then
								local x = stack[sB[si]]
								if type(x) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x % sK[si]
							elseif tg == MOP_ADDK then
								local x = stack[sB[si]]
								if type(x) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x + sK[si]
							elseif tg == MOP_SUBK then
								local x = stack[sB[si]]
								if type(x) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x - sK[si]
							elseif tg == MOP_FC2K_NUM then
								local x = stack[sB[si]]
								if type(x) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = sFn[si](x, sK[si])
							elseif tg == MOP_FC2_NUM then
								local x, y = stack[sB[si]], stack[sC[si]]
								if type(x) ~= "number" or type(y) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = sFn[si](x, y)
							elseif tg == MOP_LOADK then
								stack[sA[si]] = sK[si]
							elseif tg == MOP_LOADN then
								stack[sA[si]] = sD[si]
							elseif tg == MOP_MOVE then
								stack[sA[si]] = stack[sB[si]]
							elseif tg == MOP_FC1_TOSTR then
								local x = stack[sB[si]]
								local tx = type(x)
								if tx == "number" or tx == "string" or tx == "boolean" or tx == "nil" then
									stack[sA[si]] = toStr(x)
								else
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
							elseif tg == MOP_CONCAT3 then
								local x, y, z = stack[sB[si]], stack[sD[si]], stack[sC[si]]
								if
									(type(x) == "string" or type(x) == "number")
									and (type(y) == "string" or type(y) == "number")
									and (type(z) == "string" or type(z) == "number")
								then
									stack[sA[si]] = x .. y .. z
								else
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
							elseif tg == MOP_CONCAT2 then
								local x, y = stack[sB[si]], stack[sC[si]]
								if
									(type(x) == "string" or type(x) == "number")
									and (type(y) == "string" or type(y) == "number")
								then
									stack[sA[si]] = x .. y
								else
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
							elseif tg == MOP_LEN or tg == MOP_FC1_STRLEN then
								local x = stack[sB[si]]
								if type(x) ~= "string" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = #x
							elseif tg == MOP_FC2K_STRBYTE then
								local x = stack[sB[si]]
								if type(x) ~= "string" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = strByte(x, sK[si])
							elseif tg == MOP_FC1_STRBYTE then
								local x = stack[sB[si]]
								if type(x) ~= "string" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = strByte(x)
							elseif tg == MOP_FC3_STRSUB then
								local x, y, z = stack[sB[si]], stack[sC[si]], stack[sD[si]]
								if type(x) ~= "string" or type(y) ~= "number" or type(z) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = strSub(x, y, z)
							elseif tg == MOP_ORK then
								local x = stack[sB[si]]
								stack[sA[si]] = if x then x else sK[si]
							elseif tg == MOP_SUB then
								local x, y = stack[sB[si]], stack[sC[si]]
								if type(x) ~= "number" or type(y) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x - y
							elseif tg == MOP_MUL then
								local x, y = stack[sB[si]], stack[sC[si]]
								if type(x) ~= "number" or type(y) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x * y
							elseif tg == MOP_MOD then
								local x, y = stack[sB[si]], stack[sC[si]]
								if type(x) ~= "number" or type(y) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								stack[sA[si]] = x % y
							elseif tg == MOP_AFFINE_K then
								local x = stack[sB[si]]
								if type(x) ~= "number" then
									return bailAt(ts, done, opsByPc[sPc[si]])
								end
								local prod = x * sK[si]
								stack[sC[si]] = prod
								stack[sA[si]] = if sD[si] ~= 0 then prod - sFn[si] else prod + sFn[si]
							end
						end
						if tailKind == 1 then
							local lhs, rhs = stack[tailB], stack[tailC]
							if type(lhs) ~= "number" or type(rhs) ~= "number" then
								return bailAt(ts, done, tailBailOp)
							end
							stack[tailA] = lhs + rhs
						elseif tailKind == 2 then
							local lhs = stack[tailB]
							if type(lhs) ~= "number" then
								return bailAt(ts, done, tailBailOp)
							end
							stack[tailA] = lhs + tailK
						end
						done += 1
					end
					idx += chunk * step
					rem -= chunk
					if hasLimits then
						ts.ic += chunk * bodyCost
						stack[fa2] = idx
					end
				end
				stack[fa2] = idx
				return exitCont
			end
		end
	end

	-- SHAPE 7: Hoisted-Table Field RMW Loop (`t.k1 = (t.k2 + r) % m; ...; s += t.kN`)
	-- Recognizes arbitrary N (1..6) field-update quadruples `[GETTKS, ADD, MODK, SETTKS]` on a single
	-- hoisted plain table, followed by optional `[GETTKS, ADD_FORNLOOP]` accumulator!
	if
		ctx.interrupt == nil
		and hoistedTableReg ~= nil
		and hoistedTableReg ~= fa
		and hoistedTableReg ~= fa1
		and hoistedTableReg ~= fa2
		and nSteps >= 4
	then
		local tblReg = hoistedTableReg :: number
		local groups: { { srcK: any, rhsReg: number, rhsIsField: any?, modK: number, dstK: any, isIdx: boolean } } = {}
		local si = 1
		local okGroups = true
		while si + 3 <= nSteps do
			local s1, s2, s3, s4 = steps[si], steps[si + 1], steps[si + 2], steps[si + 3]
			-- Pattern A: `r1 = t[srcK]; r2 = r1 + rhs; r3 = r2 % modK; t[dstK] = r3` (4 steps)
			if
				s1.tag == MOP_GETTKS_HOIST
				and s2.tag == MOP_ADD
				and s2.b == s1.a
				and s3.tag == MOP_MODK
				and s3.b == s2.a
				and s4.tag == MOP_SETTKS_HOIST
				and s4.a == s3.a
			then
				groups[#groups + 1] = {
					srcK = s1.k,
					rhsReg = s2.c,
					rhsIsField = nil,
					modK = s3.k,
					dstK = s4.k,
					isIdx = s2.c == fa2,
				}
				si += 4
			-- Pattern B: `r1 = t[srcK]; r2 = t[rhsK]; r3 = r1 + r2; r4 = r3 % modK; t[dstK] = r4` (5 steps)
			elseif
				si + 4 <= nSteps
				and s1.tag == MOP_GETTKS_HOIST
				and s2.tag == MOP_GETTKS_HOIST
				and s1.a ~= s2.a
				and s3.tag == MOP_ADD
				and s3.b == s1.a
				and s3.c == s2.a
				and s4.tag == MOP_MODK
				and s4.b == s3.a
				and steps[si + 4].tag == MOP_SETTKS_HOIST
				and steps[si + 4].a == s4.a
			then
				groups[#groups + 1] = {
					srcK = s1.k,
					rhsReg = 0,
					rhsIsField = s2.k,
					modK = s4.k,
					dstK = steps[si + 4].k,
					isIdx = false,
				}
				si += 5
			else
				break
			end
		end
		-- Optional trailing `r = t[accField]; acc += r` (`ADD_FORNLOOP`)
		local accField: any = nil
		local accReg = 0
		if
			#groups >= 1
			and si == nSteps
			and steps[si].tag == MOP_GETTKS_HOIST
			and tailOp == VOP_ADD_FORNLOOP
			and tailA == tailB
			and tailC == steps[si].a
			and tailA ~= tblReg
			and tailA ~= fa
			and tailA ~= fa1
			and tailA ~= fa2
		then
			accField = steps[si].k
			accReg = tailA
			si += 1
		elseif tailOp ~= VOP_FORNLOOP then
			okGroups = false
		end
		if okGroups and #groups >= 1 and si > nSteps then
			-- Verify all intermediate temp regs are disjoint from control/table/acc regs and never read outside!
			local outsideReads = computeOutsideReads(ctx, proto, pdata, insnPcs, startIdx, tailIdx)
			if outsideReads == nil then
				okGroups = false
			else
				for _, st in steps do
					if st.tag ~= MOP_SETTKS_HOIST then
						local dst = st.a
						if
							dst == tblReg
							or dst == accReg
							or dst == fa
							or dst == fa1
							or dst == fa2
							or outsideReads[dst]
						then
							okGroups = false
							break
						end
					end
				end
			end
		end
		if okGroups and #groups >= 1 and si > nSteps then
			-- Verify all fields can be hoisted into a compact flat array of numbers!
			local keyToSlot: { [any]: number } = {}
			local keys: { any } = {}
			local function internKey(k: any): number
				local slot = keyToSlot[k]
				if slot == nil then
					slot = #keys + 1
					keyToSlot[k] = slot
					keys[slot] = k
				end
				return slot
			end
			local nG = #groups
			local gSrc: { number }, gRhsSlot: { number }, gMod: { number }, gDst: { number }, gIsIdx: { boolean } =
				table.create(nG, 0),
				table.create(nG, 0),
				table.create(nG, 0),
				table.create(nG, 0),
				table.create(nG, false)
			local allSimpleRhs = true
			for gi, g in groups do
				gSrc[gi] = internKey(g.srcK)
				gDst[gi] = internKey(g.dstK)
				gMod[gi] = g.modK
				gIsIdx[gi] = g.isIdx
				if g.rhsIsField ~= nil then
					gRhsSlot[gi] = internKey(g.rhsIsField)
				elseif g.isIdx then
					gRhsSlot[gi] = 0
				else
					allSimpleRhs = false
					break
				end
			end
			local accSlot = if accField ~= nil then internKey(accField) else 0
			local nKeys = #keys
			local bailOp = opsByPc[headerPc]
			if allSimpleRhs and nKeys <= 6 then
				-- Specialized 4-group unrolled fast path (covers 4-field dict loops with ZERO inner loop!)
				if nG == 4 and accSlot > 0 and nKeys == 4 then
					local k1, k2, k3, k4 = keys[1], keys[2], keys[3], keys[4]
					local s1, s2, s3, s4 = gSrc[1], gSrc[2], gSrc[3], gSrc[4]
					local r1, r2, r3, r4 = gRhsSlot[1], gRhsSlot[2], gRhsSlot[3], gRhsSlot[4]
					local m1, m2, m3, m4 = gMod[1], gMod[2], gMod[3], gMod[4]
					local d1, d2, d3, d4 = gDst[1], gDst[2], gDst[3], gDst[4]
					return function(stack: Stack, ts: ThreadState): any
						local tbl = stack[tblReg]
						local acc = stack[accReg]
						local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
						if
							type(tbl) ~= "table"
							or tbl == env
							or table.isfrozen(tbl)
							or getmetatable(tbl :: any) ~= nil
							or type(acc) ~= "number"
							or not isSafeIntForn(idx, lim, step)
						then
							return bailOp
						end
						local f1, f2, f3, f4 = rawget(tbl, k1), rawget(tbl, k2), rawget(tbl, k3), rawget(tbl, k4)
						if
							type(f1) ~= "number"
							or type(f2) ~= "number"
							or type(f3) ~= "number"
							or type(f4) ~= "number"
						then
							return bailOp
						end
						local f: { number } = { f1, f2, f3, f4 }
						local rem = calcFornIters(idx, lim, step)
						if not hasLimits then
							for v = idx, lim, step do
								f[d1] = (f[s1] + (if r1 == 0 then v else f[r1])) % m1
								f[d2] = (f[s2] + (if r2 == 0 then v else f[r2])) % m2
								f[d3] = (f[s3] + (if r3 == 0 then v else f[r3])) % m3
								f[d4] = (f[s4] + (if r4 == 0 then v else f[r4])) % m4
								acc += f[accSlot]
							end
							tbl[k1], tbl[k2], tbl[k3], tbl[k4] = f[1], f[2], f[3], f[4]
							stack[accReg], stack[fa2] = acc, idx + rem * step
							return exitCont
						end
						while rem > 0 do
							local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
							local endIdx = idx + (chunk - 1) * step
							for v = idx, endIdx, step do
								f[d1] = (f[s1] + (if r1 == 0 then v else f[r1])) % m1
								f[d2] = (f[s2] + (if r2 == 0 then v else f[r2])) % m2
								f[d3] = (f[s3] + (if r3 == 0 then v else f[r3])) % m3
								f[d4] = (f[s4] + (if r4 == 0 then v else f[r4])) % m4
								acc += f[accSlot]
							end
							idx += chunk * step
							rem -= chunk
							ts.ic += chunk * bodyCost
							tbl[k1], tbl[k2], tbl[k3], tbl[k4] = f[1], f[2], f[3], f[4]
							stack[accReg], stack[fa2] = acc, idx
						end
						return exitCont
					end
				end
				-- General N-group table-field RMW kernel
				return function(stack: Stack, ts: ThreadState): any
					local tbl = stack[tblReg]
					local acc = if accSlot > 0 then stack[accReg] else 0
					local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
					if
						type(tbl) ~= "table"
						or tbl == env
						or table.isfrozen(tbl)
						or getmetatable(tbl :: any) ~= nil
						or (accSlot > 0 and type(acc) ~= "number")
						or not isSafeIntForn(idx, lim, step)
					then
						return bailOp
					end
					local f: { number } = table.create(nKeys, 0)
					for ki = 1, nKeys do
						local fv = rawget(tbl, keys[ki])
						if type(fv) ~= "number" then
							return bailOp
						end
						f[ki] = fv
					end
					local rem = calcFornIters(idx, lim, step)
					while rem > 0 do
						local chunk = if hasLimits then computeSafeChunk(ctx, ts, headerPc, bodyCost, rem) else rem
						local endIdx = idx + (chunk - 1) * step
						for v = idx, endIdx, step do
							for gi = 1, nG do
								local rs = gRhsSlot[gi]
								f[gDst[gi]] = (f[gSrc[gi]] + (if rs == 0 then v else f[rs])) % gMod[gi]
							end
							if accSlot > 0 then
								acc += f[accSlot]
							end
						end
						idx += chunk * step
						rem -= chunk
						if hasLimits then
							ts.ic += chunk * bodyCost
							for ki = 1, nKeys do
								tbl[keys[ki]] = f[ki]
							end
							if accSlot > 0 then
								stack[accReg] = acc
							end
							stack[fa2] = idx
						end
					end
					if not hasLimits then
						for ki = 1, nKeys do
							tbl[keys[ki]] = f[ki]
						end
						if accSlot > 0 then
							stack[accReg] = acc
						end
						stack[fa2] = idx
					end
					return exitCont
				end
			end
		end
	end

	return nil
end

-- =========================================================================
-- Tier A-Global: Global Read-Modify-Write Numeric-For Loop
-- `for i = a, b, s do G = G + i end` (or `G = G + k`)
-- =========================================================================
local function tryCompileGlobalForn(
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto,
	env: { [any]: any },
	insnPcs: { number },
	startIdx: number,
	endIdx: number,
	tailIdx: number,
	tailOp: number,
	headerPc: number,
	fa: number,
	jumpTargets: { [number]: boolean },
	capturedRefRegs: { [number]: boolean },
	opsByPc: { [number]: Operation },
	exitCont: Operation
): Operation?
	if
		ctx.hasWriteLimits
		or ctx.interrupt ~= nil
		or ctx.getGlobal ~= nil
		or ctx.setGlobal ~= nil
		or tailOp ~= VOP_FORNLOOP
	then
		return nil
	end
	if endIdx - startIdx + 1 ~= 3 then
		return nil
	end
	local pc1, pc2, pc3 = insnPcs[startIdx], insnPcs[startIdx + 1], insnPcs[startIdx + 2]
	if jumpTargets[pc2] or jumpTargets[pc3] then
		return nil
	end
	local ops, argA, argB, argC, auxVal = pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.auxVal
	local r1, r2 = argA[pc1], argA[pc2]
	local fa1, fa2 = fa + 1, fa + 2
	if
		ops[pc1] == VOP_GETGLOBAL
		and argC[pc1] == 0
		and ops[pc2] == VOP_ADD
		and argB[pc2] == r1
		and argC[pc2] == fa2
		and ops[pc3] == VOP_SETGLOBAL
		and argC[pc3] == 0
		and argA[pc3] == r2
		and auxVal[pc3] == auxVal[pc1]
		and not capturedRefRegs[r1]
		and not capturedRefRegs[r2]
		and r1 ~= fa
		and r1 ~= fa1
		and r1 ~= fa2
		and r2 ~= fa
		and r2 ~= fa1
		and r2 ~= fa2
	then
		local outsideReads = computeOutsideReads(ctx, proto, pdata, insnPcs, startIdx, tailIdx)
		if outsideReads == nil or outsideReads[r1] or outsideReads[r2] then
			return nil
		end
		local key = auxVal[pc1]
		local hasLimits = ctx.hasLimits
		local bodyCost = 4
		local bailOp = opsByPc[headerPc]
		return function(stack: Stack, ts: ThreadState): any
			local cur = rawget(env, key)
			local lim, step, idx = stack[fa], stack[fa1], stack[fa2]
			if type(cur) ~= "number" or table.isfrozen(env) or not isSafeIntForn(idx, lim, step) then
				return bailOp
			end
			local rem = calcFornIters(idx, lim, step)
			if not hasLimits then
				for v = idx, lim, step do
					cur += v
				end
				env[key] = cur
				stack[fa2] = idx + rem * step
				return exitCont
			end
			while rem > 0 do
				local chunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, rem)
				local endIdx2 = idx + (chunk - 1) * step
				for v = idx, endIdx2, step do
					cur += v
				end
				idx += chunk * step
				rem -= chunk
				ts.ic += chunk * bodyCost
				env[key] = cur
				stack[fa2] = idx
			end
			return exitCont
		end
	end
	return nil
end

-- =========================================================================
-- Tier B: Self-Loop `while` Scan Kernel (`GETTABLE_JUMPIFCMP + ADDK_JUMPBACK`)
-- `while tbl[i] <op> pivot do i += step end`
-- =========================================================================
-- =========================================================================
-- Tier B: General Array-Scan `while` Loop Kernel
-- Supports `[optional GETUPVAL(immutable)] + (GETTABLE_JUMPIFCMP | GETTABLE + JUMPIF*) + (ADDK_JUMPBACK | ADDK/SUBK + JUMPBACK)`
-- `while tbl[i] <op> rhs do i += step end` (any <, <=, >, >= orientation)
-- =========================================================================
local function tryCompileWhileScan(
	ctx: ModuleContext,
	pdata: PredecodedProto,
	env: { [any]: any },
	upvalMutable: { boolean },
	insnPcs: { number },
	startIdx: number,
	endIdx: number,
	capturedRefRegs: { [number]: boolean },
	opsByPc: { [number]: Operation },
	effectiveOps: { [number]: Operation }
): Operation?
	if ctx.interrupt ~= nil then
		return nil
	end
	local ops, argA, argB, argC, argD, auxVal = pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
	local headerPc = insnPcs[startIdx]
	local tailPc = insnPcs[endIdx]
	local curIdx = startIdx

	-- Optional leading immutable GETUPVAL loading the scanned array table
	local uvIdx = 0
	local uvDstReg = 0
	if curIdx < endIdx and ops[insnPcs[curIdx]] == VOP_GETUPVAL then
		local upc = insnPcs[curIdx]
		local b = argB[upc]
		if upvalMutable[b] or capturedRefRegs[argA[upc]] then
			return nil
		end
		uvIdx = b
		uvDstReg = argA[upc]
		curIdx += 1
	end

	-- Match comparison head: either fused GETTABLE_JUMPIFCMP or GETTABLE + JUMPIF(LT|LE|NOTLT|NOTLE)
	-- Exact NaN-preserving `continueOp`:
	-- 0: v < rhs, 1: v <= rhs, 2: not (v <= rhs), 3: not (v < rhs)
	-- 4: v > rhs (rhs < v), 5: v >= rhs (rhs <= v), 6: not (rhs <= v), 7: not (rhs < v)
	local valReg, tblReg, idxReg, rhsReg, exitTarget, continueOp = 0, 0, 0, 0, 0, -1
	local headPc = insnPcs[curIdx]
	local headOp = ops[headPc]
	local bodyCost = if uvIdx > 0 then 1 else 0

	if headOp == VOP_GETTABLE_JUMPIFCMP then
		valReg, tblReg, idxReg = argA[headPc], argB[headPc], argC[headPc]
		local packed = auxVal[headPc]
		rhsReg = bit32.band(packed, 511)
		local sub = bit32.rshift(packed, 9)
		exitTarget = argD[headPc]
		-- sub: 0=(<)->cont not(v<rhs), 1=(<=)->cont not(v<=rhs), 2=(not<=)->cont v<=rhs, 3=(not<)->cont v<rhs
		continueOp = if sub == 3 then 0 elseif sub == 2 then 1 elseif sub == 1 then 2 else 3
		curIdx += 1
		bodyCost += 2
	elseif headOp == VOP_GETTABLE and curIdx + 1 < endIdx then
		valReg, tblReg, idxReg = argA[headPc], argB[headPc], argC[headPc]
		local cmpPc = insnPcs[curIdx + 1]
		local cmpOp = ops[cmpPc]
		local ca, cc = argA[cmpPc], argC[cmpPc]
		exitTarget = argD[cmpPc]
		if cmpOp == VOP_JUMPIFLT or cmpOp == VOP_JUMPIFLE or cmpOp == VOP_JUMPIFNOTLE or cmpOp == VOP_JUMPIFNOTLT then
			if ca == valReg and cc ~= valReg then
				rhsReg = cc
				continueOp = if cmpOp == VOP_JUMPIFNOTLT
					then 0
					elseif cmpOp == VOP_JUMPIFNOTLE then 1
					elseif cmpOp == VOP_JUMPIFLE then 2
					else 3
			elseif cc == valReg and ca ~= valReg then
				-- Swapped operands: preserve exact Luau NaN semantics!
				rhsReg = ca
				continueOp = if cmpOp == VOP_JUMPIFNOTLT
					then 4
					elseif cmpOp == VOP_JUMPIFNOTLE then 5
					elseif cmpOp == VOP_JUMPIFLE then 6
					else 7
			else
				return nil
			end
			curIdx += 2
			bodyCost += 2
		else
			return nil
		end
	else
		return nil
	end

	if uvIdx > 0 and tblReg ~= uvDstReg then
		return nil
	end

	-- Match tail step + jumpback: either fused ADDK_JUMPBACK or (ADDK|SUBK) + JUMPBACK
	local stepK: number = 0
	if curIdx == endIdx and ops[tailPc] == VOP_ADDK_JUMPBACK then
		if argA[tailPc] ~= idxReg or argB[tailPc] ~= idxReg or argD[tailPc] ~= headerPc then
			return nil
		end
		stepK = auxVal[tailPc]
		bodyCost += 2
	elseif curIdx + 1 == endIdx and ops[tailPc] == VOP_JUMPBACK and argD[tailPc] == headerPc then
		local stepPc = insnPcs[curIdx]
		local sop = ops[stepPc]
		if (sop == VOP_ADDK or sop == VOP_SUBK) and argA[stepPc] == idxReg and argB[stepPc] == idxReg then
			local k: number = auxVal[stepPc]
			stepK = if sop == VOP_SUBK then -k else k
			bodyCost += 2
		else
			return nil
		end
	else
		return nil
	end

	if
		exitTarget <= tailPc
		or capturedRefRegs[idxReg]
		or capturedRefRegs[valReg]
		or rhsReg == idxReg
		or rhsReg == valReg
		or tblReg == idxReg
		or tblReg == valReg
		or idxReg == valReg
		or (uvIdx > 0 and uvDstReg == rhsReg)
	then
		return nil
	end
	local exitCont = effectiveOps[exitTarget] or opsByPc[exitTarget]
	if exitCont == nil then
		return nil
	end

	local hasLimits = ctx.hasLimits
	local bailOp = opsByPc[headerPc]

	if not hasLimits then
		if continueOp == 0 then -- while tbl[idx] < rhs
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and v < rhs do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		elseif continueOp == 4 then -- while tbl[idx] > rhs
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and v > rhs do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		elseif continueOp == 1 then -- while tbl[idx] <= rhs
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and v <= rhs do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		elseif continueOp == 5 then -- while tbl[idx] >= rhs
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and v >= rhs do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		elseif continueOp == 2 then -- while not (tbl[idx] <= rhs)
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and not (v <= rhs) do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		elseif continueOp == 3 then -- while not (tbl[idx] < rhs)
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and not (v < rhs) do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		elseif continueOp == 6 then -- while not (rhs <= tbl[idx])
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and not (rhs <= v) do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		else -- continueOp == 7: while not (rhs < tbl[idx])
			return function(stack: Stack, ts: ThreadState): any
				local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
				local rhs, idx = stack[rhsReg], stack[idxReg]
				if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
					return bailOp
				end
				if uvIdx > 0 then
					stack[uvDstReg] = tbl
				end
				local v = rawget(tbl, idx)
				while type(v) == "number" and not (rhs < v) do
					idx += stepK
					v = rawget(tbl, idx)
				end
				stack[idxReg] = idx
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		end
	end

	-- Guarded chunked version
	return function(stack: Stack, ts: ThreadState): any
		local tbl = if uvIdx > 0 then ts.fMeta[ts.depth].upvals[uvIdx] else stack[tblReg]
		local rhs, idx = stack[rhsReg], stack[idxReg]
		if type(tbl) ~= "table" or tbl == env or type(rhs) ~= "number" or type(idx) ~= "number" then
			return bailOp
		end
		if uvIdx > 0 then
			stack[uvDstReg] = tbl
		end
		while true do
			local maxChunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, 1_000_000)
			local done = 0
			local v = rawget(tbl, idx)
			while done < maxChunk and type(v) == "number" do
				local contLoop = if continueOp == 0
					then v < rhs
					elseif continueOp == 1 then v <= rhs
					elseif continueOp == 2 then not (v <= rhs)
					elseif continueOp == 3 then not (v < rhs)
					elseif continueOp == 4 then v > rhs
					elseif continueOp == 5 then v >= rhs
					elseif continueOp == 6 then not (rhs <= v)
					else not (rhs < v)
				if not contLoop then
					stack[idxReg], stack[valReg] = idx, v
					ts.ic += done * bodyCost + 2
					return exitCont
				end
				idx += stepK
				done += 1
				v = rawget(tbl, idx)
			end
			ts.ic += done * bodyCost
			stack[idxReg] = idx
			if done < maxChunk then
				if type(v) == "number" then
					stack[valReg] = v
					return exitCont
				end
				return bailOp
			end
		end
	end
end

-- =========================================================================
-- Tier C: Generic-For `ipairs(t)` Host-Loop Kernel
-- =========================================================================
local function tryCompileForInextLoop(
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto,
	env: { [any]: any },
	insnPcs: { number },
	startIdx: number,
	endIdx: number,
	forGLoopIdx: number,
	forGLoopPc: number,
	headerPc: number,
	capturedRefRegs: { [number]: boolean },
	opsByPc: { [number]: Operation },
	exitCont: Operation
): Operation?
	if ctx.interrupt ~= nil then
		return nil
	end
	local ops, argA, argB, argC = pdata.ops, pdata.argA, pdata.argB, pdata.argC
	local fa, nvars = argA[forGLoopPc], argC[forGLoopPc]
	if nvars ~= 2 then
		return nil
	end
	local fa1, fa2, fa3, fa4 = fa + 1, fa + 2, fa + 3, fa + 4
	if capturedRefRegs[fa2] or capturedRefRegs[fa3] or capturedRefRegs[fa4] then
		return nil
	end
	-- Recognize `for i, v in ipairs(t) do s += i + v end` (2 ADDs) or `s += v` (1 ADD)
	local bodyLen = endIdx - startIdx + 1
	local hasLimits = ctx.hasLimits
	local bailOp = opsByPc[forGLoopPc]
	if bodyLen == 2 then
		local pc1, pc2 = insnPcs[startIdx], insnPcs[startIdx + 1]
		local tmpReg, accReg = argA[pc1], argA[pc2]
		if
			ops[pc1] == VOP_ADD
			and ((argB[pc1] == fa3 and argC[pc1] == fa4) or (argB[pc1] == fa4 and argC[pc1] == fa3))
			and ops[pc2] == VOP_ADD
			and accReg == argB[pc2]
			and argC[pc2] == tmpReg
			and not capturedRefRegs[accReg]
			and not capturedRefRegs[tmpReg]
			and accReg ~= tmpReg
			and accReg ~= fa
			and accReg ~= fa1
			and accReg ~= fa2
			and accReg ~= fa3
			and accReg ~= fa4
			and tmpReg ~= fa
			and tmpReg ~= fa1
			and tmpReg ~= fa2
			and tmpReg ~= fa3
			and tmpReg ~= fa4
		then
			local outsideReads = computeOutsideReads(ctx, proto, pdata, insnPcs, startIdx, forGLoopIdx)
			if outsideReads == nil or outsideReads[fa3] or outsideReads[fa4] or outsideReads[tmpReg] then
				return nil
			end
			local bodyCost = 3
			if not hasLimits then
				return function(stack: Stack): any
					local fn, tbl, acc, curIdx = stack[fa], stack[fa1], stack[accReg], stack[fa2]
					if
						(fn ~= hostInext and fn ~= inext)
						or type(tbl) ~= "table"
						or tbl == env
						or type(acc) ~= "number"
						or type(curIdx) ~= "number"
						or curIdx ~= mathFloor(curIdx)
						or mathAbs(curIdx) > MAX_SAFE_FORN_INT
					then
						return bailOp
					end
					local idx: number = curIdx
					while true do
						idx += 1
						local v = rawget(tbl, idx)
						if v == nil then
							stack[accReg], stack[fa2] = acc, idx - 1
							return exitCont
						elseif type(v) ~= "number" then
							stack[accReg], stack[fa2] = acc, idx - 1
							return bailOp
						end
						acc += idx + v
					end
				end
			end
			return function(stack: Stack, ts: ThreadState): any
				local fn, tbl, acc, curIdx = stack[fa], stack[fa1], stack[accReg], stack[fa2]
				if
					(fn ~= hostInext and fn ~= inext)
					or type(tbl) ~= "table"
					or tbl == env
					or type(acc) ~= "number"
					or type(curIdx) ~= "number"
					or curIdx ~= mathFloor(curIdx)
					or mathAbs(curIdx) > MAX_SAFE_FORN_INT
				then
					return bailOp
				end
				local idx: number = curIdx
				while true do
					local maxChunk = computeSafeChunk(ctx, ts, headerPc, bodyCost, 1_000_000)
					local done = 0
					while done < maxChunk do
						idx += 1
						local v = rawget(tbl, idx)
						if v == nil then
							stack[accReg], stack[fa2] = acc, idx - 1
							ts.ic += done * bodyCost + 1
							return exitCont
						elseif type(v) ~= "number" then
							stack[accReg], stack[fa2] = acc, idx - 1
							ts.ic += done * bodyCost
							return bailOp
						end
						acc += idx + v
						done += 1
					end
					ts.ic += done * bodyCost
					stack[accReg], stack[fa2] = acc, idx
				end
			end
		end
	elseif bodyLen == 1 then
		local pc1 = insnPcs[startIdx]
		local accReg = argA[pc1]
		if
			ops[pc1] == VOP_ADD
			and accReg == argB[pc1]
			and (argC[pc1] == fa4 or argC[pc1] == fa3)
			and not capturedRefRegs[accReg]
			and accReg ~= fa
			and accReg ~= fa1
			and accReg ~= fa2
			and accReg ~= fa3
			and accReg ~= fa4
		then
			local outsideReads = computeOutsideReads(ctx, proto, pdata, insnPcs, startIdx, forGLoopIdx)
			if outsideReads == nil or outsideReads[fa3] or outsideReads[fa4] then
				return nil
			end
			local addVal = argC[pc1] == fa4
			local bodyCost = 2
			return function(stack: Stack, ts: ThreadState): any
				local fn, tbl, acc, curIdx = stack[fa], stack[fa1], stack[accReg], stack[fa2]
				if
					(fn ~= hostInext and fn ~= inext)
					or type(tbl) ~= "table"
					or tbl == env
					or type(acc) ~= "number"
					or type(curIdx) ~= "number"
					or curIdx ~= mathFloor(curIdx)
					or mathAbs(curIdx) > MAX_SAFE_FORN_INT
				then
					return bailOp
				end
				local idx: number = curIdx
				while true do
					local maxChunk = if hasLimits
						then computeSafeChunk(ctx, ts, headerPc, bodyCost, 1_000_000)
						else 1_000_000
					local done = 0
					while done < maxChunk do
						idx += 1
						local v = rawget(tbl, idx)
						if v == nil then
							stack[accReg], stack[fa2] = acc, idx - 1
							if hasLimits then
								ts.ic += done * bodyCost + 1
							end
							return exitCont
						end
						local term = if addVal then v else idx
						if type(term) ~= "number" then
							stack[accReg], stack[fa2] = acc, idx - 1
							if hasLimits then
								ts.ic += done * bodyCost
							end
							return bailOp
						end
						acc += term
						done += 1
					end
					if hasLimits then
						ts.ic += done * bodyCost
						stack[accReg], stack[fa2] = acc, idx
					end
				end
			end
		end
	end
	return nil
end

-- =========================================================================
-- Top-Level Loop Pass (Patches loop headers in `loopHooks` map before linking)
-- =========================================================================

local function compileLoops(
	ctx: ModuleContext,
	proto: Proto,
	pdata: PredecodedProto,
	env: { [any]: any },
	upvalMutable: { boolean },
	insnPcs: { number },
	nextPcMap: { [number]: number },
	jumpTargets: { [number]: boolean },
	opsByPc: { [number]: Operation },
	effectiveOps: { [number]: Operation },
	_compiledEpoch: number
): { [number]: Operation }
	local ops, argA, argC, argD, auxVal = pdata.ops, pdata.argA, pdata.argC, pdata.argD, pdata.auxVal
	local pcToIdx: { [number]: number } = {}
	for i, pc in insnPcs do
		pcToIdx[pc] = i
	end
	local _, deadClosures, hasLiveRef = analyzeProtoLiveness(ctx, proto, pdata, insnPcs)
	local capturedRefRegs = scanCapturedRefRegs(proto, ctx.protos, deadClosures)
	local overrides: { [number]: Operation } = {}

	-- Iterate bottom-up so an outer/earlier loop exiting into a later loop captures the later loop's kernel.
	for idx = #insnPcs, 1, -1 do
		local pc = insnPcs[idx]
		local op = ops[pc]
		if op == VOP_FORNLOOP or op == VOP_ADDK_FORNLOOP or op == VOP_ADD_FORNLOOP then
			local headerPc = argD[pc]
			local startIdx = pcToIdx[headerPc]
			if startIdx ~= nil and startIdx <= idx then
				local fa = if op == VOP_FORNLOOP
					then argA[pc]
					elseif op == VOP_ADDK_FORNLOOP then argC[pc]
					else auxVal[pc]
				local fa1, fa2 = fa + 1, fa + 2
				if not (capturedRefRegs[fa] or capturedRefRegs[fa1] or capturedRefRegs[fa2]) then
					local exitPc = nextPcMap[pc]
					local exitCont = effectiveOps[exitPc] or opsByPc[exitPc]
					if exitCont ~= nil then
						-- Check single-entry body `[startIdx .. idx - 1]`
						local singleEntry = true
						for j = startIdx + 1, idx do
							if jumpTargets[insnPcs[j]] then
								singleEntry = false
								break
							end
						end
						if singleEntry then
							-- Try Tier A-Global first
							local kernel = tryCompileGlobalForn(
								ctx,
								proto,
								pdata,
								env,
								insnPcs,
								startIdx,
								idx - 1,
								idx,
								op,
								headerPc,
								fa,
								jumpTargets,
								capturedRefRegs,
								opsByPc,
								exitCont
							)
							if kernel == nil then
								local steps, stepsCost, hoistedTbl = extractPureMicroSteps(
									ctx,
									pdata,
									insnPcs,
									startIdx,
									idx - 1,
									jumpTargets,
									capturedRefRegs,
									deadClosures,
									hasLiveRef
								)
								if steps ~= nil then
									local tailCost = if op == VOP_FORNLOOP then 1 else 2
									kernel = tryCompileSpecializedForn(
										ctx,
										proto,
										pdata,
										env,
										insnPcs,
										startIdx,
										idx,
										steps,
										op,
										pc,
										headerPc,
										fa,
										stepsCost + tailCost,
										hoistedTbl,
										capturedRefRegs,
										opsByPc,
										exitCont
									)
								end
							end
							if kernel ~= nil then
								overrides[headerPc] = kernel
								effectiveOps[headerPc] = kernel
							end
						end
					end
				end
			end
		elseif op == VOP_ADDK_JUMPBACK or op == VOP_JUMPBACK then
			local headerPc = argD[pc]
			local startIdx = pcToIdx[headerPc]
			if startIdx ~= nil and startIdx < idx and idx - startIdx <= 4 then
				local singleEntry = true
				for j = startIdx + 1, idx do
					if jumpTargets[insnPcs[j]] then
						singleEntry = false
						break
					end
				end
				if singleEntry then
					local kernel = tryCompileWhileScan(
						ctx,
						pdata,
						env,
						upvalMutable,
						insnPcs,
						startIdx,
						idx,
						capturedRefRegs,
						opsByPc,
						effectiveOps
					)
					if kernel ~= nil then
						overrides[headerPc] = kernel
						effectiveOps[headerPc] = kernel
					end
				end
			end
		elseif op == VOP_FORGLOOP then
			local headerPc = argD[pc]
			local startIdx = pcToIdx[headerPc]
			if startIdx ~= nil and startIdx < idx then
				local exitPc = nextPcMap[pc]
				local exitCont = effectiveOps[exitPc] or opsByPc[exitPc]
				if exitCont ~= nil then
					local singleEntry = true
					for j = startIdx + 1, idx - 1 do
						if jumpTargets[insnPcs[j]] then
							singleEntry = false
							break
						end
					end
					if singleEntry then
						local kernel = tryCompileForInextLoop(
							ctx,
							proto,
							pdata,
							env,
							insnPcs,
							startIdx,
							idx - 1,
							idx,
							pc,
							headerPc,
							capturedRefRegs,
							opsByPc,
							exitCont
						)
						if kernel ~= nil then
							-- FORGPREP jumps straight to `forGLoopPc`, so override `forGLoopPc`!
							overrides[pc] = kernel
							effectiveOps[pc] = kernel
						end
					end
				end
			end
		end
	end

	return overrides
end

-- =========================================================================
-- Basic-Block Multi-Op Fusion Pass (Moved out of Threaded to keep cold_require lean!)
-- =========================================================================
local function fuseBasicBlocks(
	ctx: ModuleContext,
	pdata: PredecodedProto,
	env: { [any]: any },
	upvalMutable: { boolean },
	insnPcs: { number },
	nextPcMap: { [number]: number },
	jumpTargets: { [number]: boolean },
	opsByPc: { [number]: Operation },
	effectiveOps: { [number]: Operation },
	resolveAlias: (number) -> number,
	bindEffective: (number, (Operation) -> ()) -> (),
	applyOverride: (number, Operation) -> (),
	closeUpvalsFn: (ThreadState, number, number) -> ()
)
	local ops, argA, argB, argC, argD, auxVal = pdata.ops, pdata.argA, pdata.argB, pdata.argC, pdata.argD, pdata.auxVal
	local hasWriteLimits, isGuarded, hasLimits = ctx.hasWriteLimits, ctx.isGuarded, ctx.hasLimits
	local needsWrap = ctx.needsHostWrappers
	local nInsns = #insnPcs

	-- 3a. Fuse DUPTABLE + 1..2 SETTABLEKS (+ optional FASTCALL2 setmetatable) & SETTABLEKS + [GETUPVAL] + FASTCALL2 setmetatable (+ tail RETURN)
	if not hasWriteLimits and not hasLimits then
		for idx = 1, nInsns - 1 do
			local pc1 = insnPcs[idx]
			local op1 = ops[pc1]
			if op1 == VOP_DUPTABLE then
				local pc2 = insnPcs[idx + 1]
				if jumpTargets[pc2] or ops[pc2] ~= VOP_SETTABLEKS or argB[pc2] ~= argA[pc1] or argC[pc2] ~= 0 then
					continue
				end
				local tmpl = auxVal[pc1]
				local tblReg = argA[pc1]
				local valReg1, key1 = argA[pc2], auxVal[pc2]
				local hasField2, valReg2, key2, lastSetPc = false, 0, nil :: any, pc2
				if idx + 2 <= nInsns then
					local pNext = insnPcs[idx + 2]
					if
						not jumpTargets[pNext]
						and ops[pNext] == VOP_SETTABLEKS
						and argB[pNext] == tblReg
						and argC[pNext] == 0
					then
						hasField2, valReg2, key2, lastSetPc = true, argA[pNext], auxVal[pNext], pNext
					end
				end
				local afterCont: Operation = nil :: any
				bindEffective(nextPcMap[lastSetPc], function(f: Operation)
					afterCont = f
				end)
				if hasField2 then
					applyOverride(pc1, function(stack: Stack): any
						local t = table.clone(tmpl)
						stack[tblReg] = t
						t[key1] = stack[valReg1]
						t[key2] = stack[valReg2]
						return afterCont
					end)
				else
					applyOverride(pc1, function(stack: Stack): any
						local t = table.clone(tmpl)
						stack[tblReg] = t
						t[key1] = stack[valReg1]
						return afterCont
					end)
				end
			elseif op1 == VOP_SETTABLEKS and argC[pc1] == 0 and ctx.safeenv and pdata.fcInfo ~= nil then
				local tblReg, valReg, key = argB[pc1], argA[pc1], auxVal[pc1]
				local uvIdx, mtDst, fcIdx = 0, 0, idx + 1
				if fcIdx + 1 <= nInsns then
					local pUv = insnPcs[fcIdx]
					if not jumpTargets[pUv] and ops[pUv] == VOP_GETUPVAL and not upvalMutable[argB[pUv]] then
						uvIdx, mtDst, fcIdx = argB[pUv], argA[pUv], fcIdx + 1
					end
				end
				local fcPc = if fcIdx <= nInsns then insnPcs[fcIdx] else 0
				local fc = if fcPc > 0
						and not jumpTargets[fcPc]
						and ops[fcPc] == VOP_FASTCALL2
					then pdata.fcInfo[fcPc]
					else nil
				if
					fc ~= nil
					and fc.bfid == LBF_SETMETATABLE
					and fc.callB == 3
					and (fc.callNresults == 1 or fc.callNresults == -1)
					and bit32.btest(ctx.safeRootsMask, fc.rootBit)
					and argB[fcPc] == tblReg
					and (uvIdx == 0 or argC[fcPc] == mtDst)
				then
					local mtReg, ra = argC[fcPc], fc.ra
					local openTop = fc.callNresults == -1
					local afterPc = fc.afterCallPc
					local isTailRet = ops[afterPc] == VOP_RETURN
						and argA[afterPc] == ra
						and (argB[afterPc] == 0 or argB[afterPc] == 2)
					local afterCont: Operation = nil :: any
					bindEffective(afterPc, function(f: Operation)
						afterCont = f
					end)
					local retOp = if isTailRet then opsByPc[afterPc] else nil
					local slow1, slowFc = opsByPc[pc1], opsByPc[fcPc]
					applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
						local t = stack[tblReg]
						if
							type(t) == "table"
							and t ~= env
							and t ~= ctx.env
							and envContexts[t] == nil
							and not table.isfrozen(t)
							and getmetatable(t :: any) == nil
						then
							t[key] = stack[valReg]
							local mt: any
							if uvIdx > 0 then
								mt = ts.fMeta[ts.depth].upvals[uvIdx]
								stack[mtDst] = mt
							else
								mt = stack[mtReg]
							end
							if mt == nil or type(mt) == "table" then
								setmetatable(t :: any, mt :: any)
								if mt ~= nil and rawget(mt :: { [any]: unknown }, "__metatable") ~= nil then
									lockedMetaMap[t] = mt :: any
								end
								stack[ra] = t
								if openTop then
									ts.fTop[ts.depth] = ra + 1
								end
								if retOp ~= nil then
									return retOp(stack, ts)
								end
								return afterCont
							end
							return slowFc
						end
						return slow1
					end)
				end
			end
		end
	end

	-- 3b. Fuse consecutive pure register loads/moves, field+arith, upval+gettable, call/return combos!
	if not hasLimits and not isGuarded then
		local function isPureLoadOrMove(vop: number): boolean
			return vop == VOP_MOVE or vop == VOP_LOADN or vop == VOP_LOADK or vop == VOP_LOADNIL
		end
		local idx = 1
		while idx <= nInsns - 1 do
			local pc1, pc2 = insnPcs[idx], insnPcs[idx + 1]
			if not jumpTargets[pc2] and effectiveOps[pc1] == opsByPc[resolveAlias(pc1)] then
				local op1, op2 = ops[pc1], ops[pc2]
				if isPureLoadOrMove(op1) and isPureLoadOrMove(op2) then
					local a1, a2 = argA[pc1], argA[pc2]
					local b1, d1 = argB[pc1], argD[pc1]
					local b2, d2, k2 = argB[pc2], argD[pc2], auxVal[pc2]
					local afterCont: Operation = nil :: any
					bindEffective(nextPcMap[pc2], function(f: Operation)
						afterCont = f
					end)
					if op1 == VOP_MOVE and op2 == VOP_MOVE then
						applyOverride(pc1, function(stack: Stack): any
							stack[a1] = stack[b1]
							stack[a2] = stack[b2]
							return afterCont
						end)
						idx += 2
						continue
					elseif op1 == VOP_LOADN and op2 == VOP_LOADN then
						applyOverride(pc1, function(stack: Stack): any
							stack[a1] = d1
							stack[a2] = d2
							return afterCont
						end)
						idx += 2
						continue
					elseif op1 == VOP_MOVE and op2 == VOP_LOADN then
						applyOverride(pc1, function(stack: Stack): any
							stack[a1] = stack[b1]
							stack[a2] = d2
							return afterCont
						end)
						idx += 2
						continue
					elseif op1 == VOP_LOADN and op2 == VOP_MOVE then
						applyOverride(pc1, function(stack: Stack): any
							stack[a1] = d1
							stack[a2] = stack[b2]
							return afterCont
						end)
						idx += 2
						continue
					elseif op1 == VOP_MOVE and op2 == VOP_LOADK then
						applyOverride(pc1, function(stack: Stack): any
							stack[a1] = stack[b1]
							stack[a2] = k2
							return afterCont
						end)
						idx += 2
						continue
					end
				elseif
					not needsWrap
					and op1 == VOP_GETTABLEKS
					and op2 == VOP_GETTABLEKS
					and idx + 2 <= nInsns
					and not jumpTargets[insnPcs[idx + 2]]
					and ops[insnPcs[idx + 2]] == VOP_ADD
				then
					-- Fuse `r1 = t1.k1; r2 = t2.k2; r3 = rA + rB` (OOP binary metamethods like Vec/Num __add!)
					local pc3 = insnPcs[idx + 2]
					local a1, b1, k1 = argA[pc1], argB[pc1], auxVal[pc1]
					local a2, b2, k2 = argA[pc2], argB[pc2], auxVal[pc2]
					local a3, b3, c3 = argA[pc3], argB[pc3], argC[pc3]
					local afterCont: Operation = nil :: any
					bindEffective(nextPcMap[pc3], function(f: Operation)
						afterCont = f
					end)
					local slow1, slow2, slow3 = opsByPc[pc1], opsByPc[pc2], opsByPc[pc3]
					applyOverride(pc1, function(stack: Stack): any
						local t1 = stack[b1]
						if type(t1) == "table" and t1 ~= env then
							local v1 = rawget(t1, k1)
							if v1 ~= nil then
								stack[a1] = v1
								local t2 = stack[b2]
								if type(t2) == "table" and t2 ~= env then
									local v2 = rawget(t2, k2)
									if v2 ~= nil then
										stack[a2] = v2
										local lhs, rhs = stack[b3], stack[c3]
										if type(lhs) == "number" and type(rhs) == "number" then
											stack[a3] = lhs + rhs
											return afterCont
										end
										return slow3
									end
								end
								return slow2
							end
						end
						return slow1
					end)
					idx += 3
					continue
				elseif not needsWrap and op1 == VOP_GETTABLEKS and op2 == VOP_ADD then
					-- Fuse `r1 = t1.k1; r2 = rA + rB` (OOP methods like self.v + v!)
					local a1, b1, k1 = argA[pc1], argB[pc1], auxVal[pc1]
					local a2, b2, c2 = argA[pc2], argB[pc2], argC[pc2]
					local afterCont: Operation = nil :: any
					bindEffective(nextPcMap[pc2], function(f: Operation)
						afterCont = f
					end)
					local slow1, slow2 = opsByPc[pc1], opsByPc[pc2]
					applyOverride(pc1, function(stack: Stack): any
						local t1 = stack[b1]
						if type(t1) == "table" and t1 ~= env then
							local v1 = rawget(t1, k1)
							if v1 ~= nil then
								stack[a1] = v1
								local lhs, rhs = stack[b2], stack[c2]
								if type(lhs) == "number" and type(rhs) == "number" then
									stack[a2] = lhs + rhs
									return afterCont
								end
								return slow2
							end
						end
						return slow1
					end)
					idx += 2
					continue
				elseif
					op1 == VOP_GETUPVAL
					and not upvalMutable[argB[pc1]]
					and op2 == VOP_GETUPVAL
					and not upvalMutable[argB[pc2]]
				then
					-- Fuse consecutive immutable GETUPVAL loads
					local a1, u1 = argA[pc1], argB[pc1]
					local a2, u2 = argA[pc2], argB[pc2]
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
				elseif
					op1 == VOP_GETUPVAL
					and not upvalMutable[argB[pc1]]
					and op2 == VOP_SUBK
					and idx + 2 <= nInsns
					and not jumpTargets[insnPcs[idx + 2]]
					and ops[insnPcs[idx + 2]] == VOP_CALL
					and argB[insnPcs[idx + 2]] == 2
					and argC[insnPcs[idx + 2]] == 1
					and argA[pc1] == argA[insnPcs[idx + 2]]
					and argA[pc2] == argA[pc1] + 1
				then
					local pc3 = insnPcs[idx + 2]
					local fnReg, uvIdx = argA[pc1], argB[pc1]
					local a2, b2, k2 = argA[pc2], argB[pc2], auxVal[pc2]
					local callOp = opsByPc[pc3]
					local slowOp = opsByPc[pc2]
					applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
						stack[fnReg] = ts.fMeta[ts.depth].upvals[uvIdx]
						local lhs = stack[b2]
						if type(lhs) == "number" then
							stack[a2] = lhs - k2
							return callOp(stack, ts)
						end
						return slowOp(stack, ts)
					end)
					idx += 3
					continue
				elseif
					(op1 == VOP_SUBK or op1 == VOP_ADDK)
					and op2 == VOP_CALL
					and argB[pc2] == 2
					and argC[pc2] == 1
					and argA[pc1] == argA[pc2] + 1
				then
					local a1, b1, k1 = argA[pc1], argB[pc1], auxVal[pc1]
					local callOp = opsByPc[pc2]
					local slowOp = opsByPc[pc1]
					if op1 == VOP_SUBK then
						applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
							local lhs = stack[b1]
							if type(lhs) == "number" then
								stack[a1] = lhs - k1
								return callOp(stack, ts)
							end
							return slowOp(stack, ts)
						end)
					else
						applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
							local lhs = stack[b1]
							if type(lhs) == "number" then
								stack[a1] = lhs + k1
								return callOp(stack, ts)
							end
							return slowOp(stack, ts)
						end)
					end
					idx += 2
					continue
				elseif
					(op1 == VOP_ADD or op1 == VOP_SUB or op1 == VOP_MUL)
					and op2 == VOP_RETURN
					and argB[pc2] == 2
					and argA[pc1] == argA[pc2]
				then
					local a1, b1, c1 = argA[pc1], argB[pc1], argC[pc1]
					local retOp = opsByPc[pc2]
					local slowOp = opsByPc[pc1]
					if op1 == VOP_ADD then
						applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
							local lhs, rhs = stack[b1], stack[c1]
							if type(lhs) == "number" and type(rhs) == "number" then
								stack[a1] = lhs + rhs
								return retOp(stack, ts)
							end
							return slowOp(stack, ts)
						end)
					elseif op1 == VOP_SUB then
						applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
							local lhs, rhs = stack[b1], stack[c1]
							if type(lhs) == "number" and type(rhs) == "number" then
								stack[a1] = lhs - rhs
								return retOp(stack, ts)
							end
							return slowOp(stack, ts)
						end)
					else
						applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
							local lhs, rhs = stack[b1], stack[c1]
							if type(lhs) == "number" and type(rhs) == "number" then
								stack[a1] = lhs * rhs
								return retOp(stack, ts)
							end
							return slowOp(stack, ts)
						end)
					end
					idx += 2
					continue
				elseif (op1 == VOP_ADDK or op1 == VOP_SUBK) and (op2 == VOP_ADDK or op2 == VOP_SUBK) then
					-- Fuse consecutive counter increments/decrements (e.g. `i += 1; j -= 1`)
					local a1, b1, k1: number = argA[pc1], argB[pc1], auxVal[pc1]
					local a2, b2, k2: number = argA[pc2], argB[pc2], auxVal[pc2]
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
				elseif op1 == VOP_ADDK and op2 == VOP_MOVE then
					local a1, b1, k1 = argA[pc1], argB[pc1], auxVal[pc1]
					local a2, b2 = argA[pc2], argB[pc2]
					local afterCont: Operation = nil :: any
					bindEffective(nextPcMap[pc2], function(f: Operation)
						afterCont = f
					end)
					local slowOp = opsByPc[pc1]
					applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
						local lhs = stack[b1]
						if type(lhs) == "number" then
							stack[a1] = lhs + k1
							stack[a2] = stack[b2]
							return afterCont
						end
						return slowOp(stack, ts)
					end)
					idx += 2
					continue
				elseif op1 == VOP_ADD and op2 == VOP_ADD then
					local a1, b1, c1 = argA[pc1], argB[pc1], argC[pc1]
					local a2, b2, c2 = argA[pc2], argB[pc2], argC[pc2]
					local afterCont: Operation = nil :: any
					bindEffective(nextPcMap[pc2], function(f: Operation)
						afterCont = f
					end)
					local slow1, slow2 = opsByPc[pc1], opsByPc[pc2]
					applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
						local x1, y1 = stack[b1], stack[c1]
						if type(x1) == "number" and type(y1) == "number" then
							stack[a1] = x1 + y1
							local x2, y2 = stack[b2], stack[c2]
							if type(x2) == "number" and type(y2) == "number" then
								stack[a2] = x2 + y2
								return afterCont
							end
							return slow2(stack, ts)
						end
						return slow1(stack, ts)
					end)
					idx += 2
					continue
				elseif op1 == VOP_MOVE and op2 == VOP_FORNLOOP then
					local dst, src = argA[pc1], argB[pc1]
					local fa, target = argA[pc2], argD[pc2]
					local fa1, fa2 = fa + 1, fa + 2
					local loopCont: Operation = nil :: any
					local exitCont: Operation = nil :: any
					bindEffective(target, function(f: Operation)
						loopCont = f
					end)
					bindEffective(nextPcMap[pc2], function(f: Operation)
						exitCont = f
					end)
					applyOverride(pc1, function(stack: Stack): any
						stack[dst] = stack[src]
						local step = stack[fa1]
						local nextI = stack[fa2] + step
						stack[fa2] = nextI
						if if step > 0 then nextI <= stack[fa] else stack[fa] <= nextI then
							return loopCont
						end
						return exitCont
					end)
					idx += 2
					continue
				elseif op1 == VOP_CLOSEUPVALS and op2 == VOP_FORNLOOP then
					local fromReg = argA[pc1]
					local fa, target = argA[pc2], argD[pc2]
					local fa1, fa2 = fa + 1, fa + 2
					local loopCont: Operation = nil :: any
					local exitCont: Operation = nil :: any
					bindEffective(target, function(f: Operation)
						loopCont = f
					end)
					bindEffective(nextPcMap[pc2], function(f: Operation)
						exitCont = f
					end)
					applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
						local d = ts.depth
						if ts.fHasOpenUv[d] then
							local count = ts.fOpenUvCount[d]
							if count == 1 then
								local regs = ts.fOpenUvRegs[d] :: { number }
								local r1 = regs[1]
								if r1 >= fromReg then
									local objs = ts.fOpenUvObjs[d] :: { RuntimeEnv.Upval }
									local uv = objs[1]
									uv[3], uv[1], uv[2] = stack[r1], uv, 3
									regs[1], objs[1] = nil :: any, nil :: any
									ts.fOpenUvCount[d], ts.fHasOpenUv[d] = 0, false
								end
							else
								closeUpvalsFn(ts, d, fromReg)
							end
						end
						local step = stack[fa1]
						local nextI = stack[fa2] + step
						stack[fa2] = nextI
						if if step > 0 then nextI <= stack[fa] else stack[fa] <= nextI then
							return loopCont
						end
						return exitCont
					end)
					idx += 2
					continue
				elseif
					op1 == VOP_GETUPVAL
					and (op2 == VOP_ADDK or op2 == VOP_ADD)
					and idx + 2 <= nInsns
					and not jumpTargets[insnPcs[idx + 2]]
					and ops[insnPcs[idx + 2]] == VOP_SETUPVAL
					and argB[pc1] == argB[insnPcs[idx + 2]]
					and argB[pc2] == argA[pc1]
					and argA[pc2] == argA[insnPcs[idx + 2]]
				then
					local pc3 = insnPcs[idx + 2]
					local uvIdx = argB[pc1]
					if upvalMutable[uvIdx] then
						local a1, a2 = argA[pc1], argA[pc2]
						local afterCont: Operation = nil :: any
						bindEffective(nextPcMap[pc3], function(f: Operation)
							afterCont = f
						end)
						local slowOp = opsByPc[pc1]
						if op2 == VOP_ADDK then
							local k2 = auxVal[pc2]
							applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
								local uv = ts.fMeta[ts.depth].upvals[uvIdx]
								local cur = uv[1][uv[2]]
								if type(cur) == "number" then
									local nxt = cur + k2
									stack[a1] = cur
									stack[a2] = nxt
									uv[1][uv[2]] = nxt
									return afterCont
								end
								return slowOp(stack, ts)
							end)
						else
							local c2 = argC[pc2]
							applyOverride(pc1, function(stack: Stack, ts: ThreadState): any
								local uv = ts.fMeta[ts.depth].upvals[uvIdx]
								local cur = uv[1][uv[2]]
								local rhs = if c2 == a1 then cur else stack[c2]
								if type(cur) == "number" and type(rhs) == "number" then
									local nxt = cur + rhs
									stack[a1] = cur
									stack[a2] = nxt
									uv[1][uv[2]] = nxt
									return afterCont
								end
								return slowOp(stack, ts)
							end)
						end
						idx += 3
						continue
					end
				end
			end
			idx += 1
		end
	end
end

return table.freeze({
	compileLoops = compileLoops,
	fuseBasicBlocks = fuseBasicBlocks,
})
