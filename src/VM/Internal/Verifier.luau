--!strict
-- Bytecode module verification and predecoding for the Luau VM.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeCodec = require("../../Internal/BytecodeCodec")
local BytecodeDefs = require("../../Internal/BytecodeDefs")
local CallerError = require("../../Internal/CallerError")
local Fastcalls = require("./Fastcalls")
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../../Types")

CallerError.registerSource()

type Proto = Types.Proto
type ProtoModule = Types.ProtoModule
type FastcallDesc = Fastcalls.FastcallDesc
type ProtoTemplate = RuntimeEnv.ProtoTemplate
type PredecodedProto = RuntimeEnv.PredecodedProto

local Opcodes, Tags, Captures, Builtins =
	BytecodeDefs.Opcodes, BytecodeDefs.Tags, BytecodeDefs.Captures, BytecodeDefs.Builtins
local FASTCALL_HANDLERS = Fastcalls.FASTCALL_HANDLERS
local BUILTIN_ROOT_BIT, ROOT_BITS, ALL_SAFE_ROOTS, SAFE_ROOT_VALUES =
	RuntimeEnv.BUILTIN_ROOT_BIT, RuntimeEnv.ROOT_BITS, RuntimeEnv.ALL_SAFE_ROOTS, RuntimeEnv.SAFE_ROOT_VALUES
local SAFE_INVALIDATION_KEYS, VOP, RAW_TO_VOP = RuntimeEnv.SAFE_INVALIDATION_KEYS, RuntimeEnv.VOP, RuntimeEnv.RAW_TO_VOP

local LBC_CONSTANT_NIL, LBC_CONSTANT_BOOLEAN, LBC_CONSTANT_NUMBER, LBC_CONSTANT_STRING =
	Tags.LBC_CONSTANT_NIL, Tags.LBC_CONSTANT_BOOLEAN, Tags.LBC_CONSTANT_NUMBER, Tags.LBC_CONSTANT_STRING
local LBC_CONSTANT_IMPORT, LBC_CONSTANT_TABLE, LBC_CONSTANT_CLOSURE =
	Tags.LBC_CONSTANT_IMPORT, Tags.LBC_CONSTANT_TABLE, Tags.LBC_CONSTANT_CLOSURE
local LBC_CONSTANT_VECTOR, LBC_CONSTANT_TABLE_WITH_CONSTANTS, LBC_CONSTANT_CLASS_SHAPE, LBC_CONSTANT_VECTORD =
	Tags.LBC_CONSTANT_VECTOR,
	Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS,
	Tags.LBC_CONSTANT_CLASS_SHAPE,
	Tags.LBC_CONSTANT_VECTORD

local LOP_LOADK, LOP_LOADKX, LOP_GETGLOBAL, LOP_SETGLOBAL, LOP_GETIMPORT, LOP_CAPTURE, LOP_CALL, LOP_CALLFB =
	Opcodes.LOP_LOADK,
	Opcodes.LOP_LOADKX,
	Opcodes.LOP_GETGLOBAL,
	Opcodes.LOP_SETGLOBAL,
	Opcodes.LOP_GETIMPORT,
	Opcodes.LOP_CAPTURE,
	Opcodes.LOP_CALL,
	Opcodes.LOP_CALLFB
local LOP_FASTCALL1, LOP_FASTCALL2, LOP_FASTCALL2K, LOP_FASTCALL3 =
	Opcodes.LOP_FASTCALL1, Opcodes.LOP_FASTCALL2, Opcodes.LOP_FASTCALL2K, Opcodes.LOP_FASTCALL3

do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	RuntimeEnv.registerVmChunkPrefix(string.match(tostring(sample), "^(.*):%d+: @$") or "")
end

local OP_FLAG_TWOWORD, OP_FLAG_JUMPD, OP_KIND_MASK = 0x80, 0x40, 0x3f
local VK_PLAIN, VK_FUSE_MISC, VK_STR_K, VK_NUM_K, VK_SCALAR_K = 1, 2, 3, 4, 5
local VK_CALL, VK_GETIMPORT, VK_RET_VARARG, VK_JUMPIFCMP, VK_FASTCALL = 6, 7, 8, 9, 10
local VK_DUPTABLE, VK_NEWCLOSURE, VK_DUPCLOSURE, VK_UPVAL, VK_JUMPXEQK = 11, 12, 13, 14, 15
local VK_FORGLOOP, VK_SETLIST, VK_LOADB, VK_CONCAT, VK_CLOSEUPVALS, VK_JUMPX, VK_FASTPCALL = 16, 17, 18, 19, 20, 21, 22

local TWO_WORD_OP_ARR: { boolean }, CLASS_OPCODE_ARR: { boolean } = table.create(256, false), table.create(256, false)
local OP_VERIFY_META, OP_REG_MASK, OP_NZ_MODE, SCALAR_TAG_BUF =
	buffer.create(256), buffer.create(256), buffer.create(256), buffer.create(16)
local INLINE_FC1_ARR: { boolean }, INLINE_FC2_ARR: { boolean } = table.create(256, false), table.create(256, false)
local VOP_WRITE_KIND: { [number]: number } = {}
local LOP_FORNPREP, LOP_FORNLOOP, LOP_LOADB_OP, LOP_JUMPX_OP =
	Opcodes.LOP_FORNPREP, Opcodes.LOP_FORNLOOP, Opcodes.LOP_LOADB, Opcodes.LOP_JUMPX
local LOP_FORGPREP, LOP_FORGPREP_INEXT, LOP_FORGPREP_NEXT, LOP_FORGLOOP =
	Opcodes.LOP_FORGPREP, Opcodes.LOP_FORGPREP_INEXT, Opcodes.LOP_FORGPREP_NEXT, Opcodes.LOP_FORGLOOP
local LOP_SETUPVAL, LOP_NEWCLOSURE, LOP_DUPCLOSURE =
	Opcodes.LOP_SETUPVAL, Opcodes.LOP_NEWCLOSURE, Opcodes.LOP_DUPCLOSURE
local LOP_COVERAGE, LOP_GETUDATAKS, LOP_SETUDATAKS, LOP_NAMECALLUDATA =
	Opcodes.LOP_COVERAGE, Opcodes.LOP_GETUDATAKS, Opcodes.LOP_SETUDATAKS, Opcodes.LOP_NAMECALLUDATA

do
	local opTbl, bTbl = (Opcodes :: unknown) :: { [string]: number }, (Builtins :: unknown) :: { [string]: number }
	for _, tag in
		{
			LBC_CONSTANT_NIL,
			LBC_CONSTANT_BOOLEAN,
			LBC_CONSTANT_NUMBER,
			LBC_CONSTANT_STRING,
			LBC_CONSTANT_VECTOR,
			LBC_CONSTANT_VECTORD,
		}
	do
		buffer.writeu8(SCALAR_TAG_BUF, tag, 1)
	end
	local kindMap: { [number]: number } = {}
	for k, spec in
		{
			"NOP BREAK JUMP JUMPBACK PREPVARARGS COVERAGE LOADNIL JUMPIF JUMPIFNOT MOVE NOT MINUS LENGTH GETTABLEN SETTABLEN GETTABLE SETTABLE SUB MUL DIV MOD POW AND OR IDIV FORNPREP FORNLOOP FORGPREP_INEXT FORGPREP_NEXT FORGPREP",
			"LOADN NEWTABLE JUMPXEQKNIL JUMPXEQKB CMPPROTO ADD",
			"GETTABLEKS SETTABLEKS GETGLOBAL SETGLOBAL NAMECALL GETUDATAKS SETUDATAKS NAMECALLUDATA",
			"ADDK SUBK MULK DIVK MODK POWK IDIVK SUBRK DIVRK",
			"LOADK LOADKX ANDK ORK",
			"CALL CALLFB",
			"GETIMPORT",
			"RETURN GETVARARGS",
			"JUMPIFEQ JUMPIFLE JUMPIFLT JUMPIFNOTEQ JUMPIFNOTLE JUMPIFNOTLT",
			"FASTCALL FASTCALL1 FASTCALL2 FASTCALL2K FASTCALL3",
			"DUPTABLE",
			"NEWCLOSURE",
			"DUPCLOSURE",
			"GETUPVAL SETUPVAL",
			"JUMPXEQKN JUMPXEQKS",
			"FORGLOOP",
			"SETLIST",
			"LOADB",
			"CONCAT",
			"CLOSEUPVALS",
			"JUMPX",
			"FASTPCALL",
		}
	do
		for name in string.gmatch(spec, "%S+") do
			kindMap[opTbl["LOP_" .. name]] = k
		end
	end
	for mode, spec in
		{
			"LOADNIL LOADN NEWTABLE JUMPIF JUMPIFNOT JUMPXEQKNIL JUMPXEQKB JUMPXEQKN JUMPXEQKS CMPPROTO CALL CALLFB LOADK LOADKX GETIMPORT GETGLOBAL SETGLOBAL DUPTABLE NEWCLOSURE DUPCLOSURE GETUPVAL SETUPVAL SETLIST LOADB JUMPIFEQ JUMPIFLE JUMPIFLT JUMPIFNOTEQ JUMPIFNOTLE JUMPIFNOTLT",
			"MOVE NOT MINUS LENGTH GETTABLEN SETTABLEN GETTABLEKS SETTABLEKS ADDK SUBK MULK DIVK MODK POWK IDIVK ANDK ORK GETUDATAKS SETUDATAKS",
			"GETTABLE SETTABLE ADD SUB MUL DIV MOD POW AND OR IDIV CONCAT",
			"SUBRK DIVRK",
			"NAMECALL NAMECALLUDATA",
			"FORNPREP FORNLOOP FORGPREP_INEXT FORGPREP_NEXT FORGPREP",
		}
	do
		for name in string.gmatch(spec, "%S+") do
			buffer.writeu8(OP_REG_MASK, opTbl["LOP_" .. name], mode)
		end
	end
	for _, entry in
		{
			{ 8, "LOADNIL LOADN LOADK LOADKX GETGLOBAL GETUPVAL GETIMPORT NEWTABLE DUPTABLE" },
			{ 10, "MOVE GETTABLEKS GETTABLEN ADDK SUBK MULK DIVK MODK POWK IDIVK ANDK ORK NOT MINUS LENGTH" },
			{ 12, "SUBRK DIVRK" },
			{ 14, "GETTABLE ADD SUB MUL DIV MOD POW IDIV AND OR" },
			{ 3, "SETTABLEKS SETTABLEN" },
			{ 7, "SETTABLE" },
			{ 1, "SETGLOBAL SETUPVAL" },
			{ 16, "JUMP JUMPBACK JUMPX" },
			{ 17, "JUMPIF JUMPIFNOT JUMPXEQKNIL JUMPXEQKB JUMPXEQKN JUMPXEQKS" },
			{ 32, "LOADB" },
			{ 64, "NAMECALL" },
			{ 96, "CALL CALLFB" },
			{ 128, "RETURN" },
			{ 160, "JUMPIFEQ JUMPIFLE JUMPIFLT JUMPIFNOTEQ JUMPIFNOTLE JUMPIFNOTLT" },
			{ 192, "FORNPREP FORNLOOP" },
			{ 224, "PREPVARARGS NOP COVERAGE BREAK" },
		} :: { { any } }
	do
		for name in string.gmatch(entry[2] :: string, "%S+") do
			buffer.writeu8(OP_NZ_MODE, opTbl["LOP_" .. name], entry[1] :: number)
		end
	end
	local opLengths, isJumpD = BytecodeDefs.opLengths, BytecodeDefs.isJumpD
	for op = 0, 255 do
		local isTwo = opLengths[op] == 2
		if isTwo then
			TWO_WORD_OP_ARR[op + 1] = true
		end
		local k = kindMap[op] or 0
		if k ~= 0 then
			buffer.writeu8(
				OP_VERIFY_META,
				op,
				k + (if isTwo then OP_FLAG_TWOWORD else 0) + (if isJumpD[op] then OP_FLAG_JUMPD else 0)
			)
		end
	end
	for name in string.gmatch("NEWCLASS NEWCLASSMEMBER CONSTRUCT FINCONSTRUCT GETPRIVATEFIELD SETPRIVATEFIELD", "%S+") do
		CLASS_OPCODE_ARR[opTbl["LOP_" .. name] + 1] = true
	end
	for name in
		string.gmatch(
			"MATH_ABS MATH_FLOOR MATH_CEIL MATH_SQRT MATH_SIN MATH_COS TYPE STRING_BYTE STRING_LEN TOSTRING",
			"%S+"
		)
	do
		INLINE_FC1_ARR[bTbl["LBF_" .. name] + 1] = true
	end
	for name in
		string.gmatch(
			"BIT32_BXOR BIT32_BAND BIT32_BOR BIT32_LSHIFT BIT32_RSHIFT MATH_MIN MATH_MAX STRING_BYTE STRING_SUB SETMETATABLE",
			"%S+"
		)
	do
		INLINE_FC2_ARR[bTbl["LBF_" .. name] + 1] = true
	end
	VOP_WRITE_KIND[VOP.FORGLOOP], VOP_WRITE_KIND[VOP.CALL], VOP_WRITE_KIND[VOP.GETVARARGS] = 4, 5, 6
	VOP_WRITE_KIND[VOP.CAPTURE], VOP_WRITE_KIND[VOP.FASTPCALL] = 7, 9
	for k, spec in
		{
			[0] = "NOP BREAK COVERAGE PREPVARARGS JUMP JUMPBACK JUMPX JUMPIF JUMPIFNOT JUMPIFEQ JUMPIFLE JUMPIFLT JUMPIFNOTEQ JUMPIFNOTLE JUMPIFNOTLT JUMPXEQKNIL JUMPXEQKB JUMPXEQKN JUMPXEQKS RETURN SETTABLE SETTABLEN SETTABLEKS SETUDATAKS SETGLOBAL SETUPVAL SETLIST CLOSEUPVALS NATIVECALL",
			[1] = "MOVE LOADNIL LOADB LOADN LOADK LOADKX GETGLOBAL GETUPVAL GETIMPORT GETTABLE GETTABLEKS GETTABLEN GETUDATAKS NEWCLOSURE DUPCLOSURE DUPTABLE NEWTABLE ADD SUB MUL DIV MOD POW IDIV ADDK SUBK MULK DIVK MODK POWK IDIVK SUBRK DIVRK AND OR ANDK ORK CONCAT NOT MINUS LENGTH CMPPROTO",
			[2] = "NAMECALL NAMECALLUDATA",
			[3] = "FORNPREP FORNLOOP FORNLOOP_SLOW FORGPREP FORGPREP_INEXT FORGPREP_NEXT",
			[8] = "FASTCALL FASTCALL1 FASTCALL2 FASTCALL2K FASTCALL3",
		}
	do
		for name in string.gmatch(spec, "%S+") do
			VOP_WRITE_KIND[VOP[name]] = k
		end
	end
	table.freeze(VOP_WRITE_KIND)
end

local function isSafeFornLoop(
	pcode: { number },
	ops: { number },
	argA: { number },
	argB: { number },
	argC: { number },
	argD: { number },
	auxVal: { [number]: any },
	fcRa: { [number]: number }?,
	fcInfo: { [number]: FastcallDesc }?,
	clen: number,
	pc: number
): boolean
	local a, target = argA[pc], argD[pc]
	local prev = target - 1
	if prev < 1 or target > pc or ops[prev] ~= VOP.FORNPREP or argA[prev] ~= a or argD[prev] ~= pc + 1 then
		return false
	end
	local aEnd, opMeta, k = a + 2, OP_VERIFY_META, 1
	while k <= clen do
		local rawOp = bit32.band(pcode[k], 0xff)
		local meta = buffer.readu8(opMeta, rawOp)
		local vop = ops[k]
		if vop == VOP.CAPTURE and argA[k] == 1 and argB[k] >= a and argB[k] <= aEnd then
			return false
		end
		if k < target or k > pc then
			local isJumpD = bit32.band(meta, OP_FLAG_JUMPD) ~= 0 or rawOp == LOP_JUMPX_OP
			local dst = if VOP_WRITE_KIND[vop] == 8
				then (if fcInfo ~= nil and fcInfo[k] ~= nil then fcInfo[k].afterCallPc else 0)
				elseif isJumpD or vop == VOP.FASTPCALL then argD[k]
				elseif rawOp == LOP_LOADB_OP and argC[k] ~= k + 1 then argC[k]
				else 0
			if dst >= target and dst <= pc then
				return false
			end
		elseif k < pc then
			local wk = VOP_WRITE_KIND[vop]
			if wk == nil then
				return false
			elseif wk > 0 then
				local ra, lo, hi = if wk == 9 then auxVal[k] else argA[k], 1, 0
				if wk <= 3 then
					lo, hi = ra, ra + wk - 1
				elseif wk == 4 then
					lo, hi = ra + 2, ra + 2 + argC[k]
				elseif wk == 5 or wk == 9 then
					local nr = argC[k]
					lo, hi = if nr ~= 0 then ra else 1, if nr < 0 then 256 elseif nr > 0 then ra + nr - 1 else 0
				elseif wk == 6 then
					local b = argB[k]
					lo, hi = if b ~= 1 then ra else 1, if b == 0 then 256 elseif b > 1 then ra + b - 2 else 0
				elseif wk == 7 and ra == 1 then
					lo, hi = argB[k], argB[k]
				elseif wk == 8 then
					local fc = if fcInfo ~= nil then fcInfo[k] else nil
					if fc ~= nil then
						local nr = fc.callNresults
						lo = if nr ~= 0 then fc.ra else 1
						hi = if nr < 0 then 256 elseif nr > 0 then fc.ra + nr - 1 else 0
					elseif fcRa ~= nil and fcRa[k] ~= nil then
						lo, hi = fcRa[k], fcRa[k]
					end
				end
				if lo <= aEnd and hi >= a then
					return false
				end
			end
		end
		k += if meta >= OP_FLAG_TWOWORD then 2 else 1
	end
	return true
end

@native
local function isSafeFornLoopRaw(pcode: { number }, clen: number, pc: number): boolean
	local insnPc = pcode[pc]
	local a = bit32.band(bit32.rshift(insnPc, 8), 0xff) + 1
	local uPc = bit32.rshift(insnPc, 16)
	local target = pc + 1 + (if uPc >= 0x8000 then uPc - 0x10000 else uPc)
	local prev = target - 1
	if prev < 1 or target > pc then
		return false
	end
	local prevInsn = pcode[prev]
	if bit32.band(prevInsn, 0xff) ~= LOP_FORNPREP then
		return false
	end
	local prevA = bit32.band(bit32.rshift(prevInsn, 8), 0xff) + 1
	local uPrev = bit32.rshift(prevInsn, 16)
	local prevTarget = prev + 1 + (if uPrev >= 0x8000 then uPrev - 0x10000 else uPrev)
	if prevA ~= a or prevTarget ~= pc + 1 then
		return false
	end
	local aEnd, opMeta, k = a + 2, OP_VERIFY_META, 1
	while k <= clen do
		local w = pcode[k]
		local rawOp = bit32.band(w, 0xff)
		local meta = buffer.readu8(opMeta, rawOp)
		local vop = RAW_TO_VOP[rawOp + 1]
		local a1 = bit32.band(bit32.rshift(w, 8), 0xff) + 1
		local b1 = bit32.band(bit32.rshift(w, 16), 0xff) + 1
		local cRaw = bit32.rshift(w, 24)
		if rawOp == LOP_CAPTURE and a1 == 2 and b1 >= a and b1 <= aEnd then
			return false
		end
		if k < target or k > pc then
			local wk = VOP_WRITE_KIND[vop]
			local dst = 0
			if wk == 8 or vop == VOP.FASTPCALL then
				local callPc = k + 1 + cRaw
				local callInsn = pcode[callPc]
				if type(callInsn) == "number" then
					dst = callPc + (if bit32.band(callInsn, 0xff) == LOP_CALLFB then 2 else 1)
				end
			elseif bit32.band(meta, OP_FLAG_JUMPD) ~= 0 then
				local u = bit32.rshift(w, 16)
				dst = k + 1 + (if u >= 0x8000 then u - 0x10000 else u)
			elseif rawOp == LOP_JUMPX_OP then
				local e = bit32.rshift(w, 8)
				dst = k + 1 + (if e >= 0x800000 then e - 0x1000000 else e)
			elseif rawOp == LOP_LOADB_OP and cRaw ~= 0 then
				dst = k + 1 + cRaw
			end
			if dst >= target and dst <= pc then
				return false
			end
		elseif k < pc then
			local wk = VOP_WRITE_KIND[vop]
			if wk == nil then
				return false
			elseif wk > 0 then
				local lo, hi = 1, 0
				if wk <= 3 then
					lo, hi = a1, a1 + wk - 1
				elseif wk == 4 then
					lo, hi = a1 + 2, a1 + 2 + bit32.band(pcode[k + 1], 0xff)
				elseif wk == 5 then
					local nr = cRaw - 1
					lo = if nr ~= 0 then a1 else 1
					hi = if nr < 0 then 256 elseif nr > 0 then a1 + nr - 1 else 0
				elseif wk == 6 then
					local bRaw = b1 - 1
					lo = if bRaw ~= 1 then a1 else 1
					hi = if bRaw == 0 then 256 elseif bRaw > 1 then a1 + bRaw - 2 else 0
				elseif wk == 7 and a1 == 2 then
					lo, hi = b1, b1
				elseif wk == 8 or wk == 9 then
					local callPc = k + 1 + cRaw
					local callInsn = pcode[callPc]
					if type(callInsn) == "number" then
						local ra = bit32.band(bit32.rshift(callInsn, 8), 0xff) + 1
						local nr = bit32.rshift(callInsn, 24) - 1
						lo = if nr ~= 0 then ra else 1
						hi = if nr < 0 then 256 elseif nr > 0 then ra + nr - 1 else 0
					end
				end
				if lo <= aEnd and hi >= a then
					return false
				end
			end
		end
		k += if meta >= OP_FLAG_TWOWORD then 2 else 1
	end
	return true
end

local DUPTABLE_SEEDS: { [number]: { [unknown]: unknown } } = { [0] = table.freeze({} :: { [unknown]: unknown }) }
do
	local sz = 1
	while sz <= 256 do
		local t: { [unknown]: unknown } = {}
		for i = 1, sz do
			t["_" .. tostring(i)] = true
		end
		table.clear(t)
		DUPTABLE_SEEDS[sz] = table.freeze(t)
		sz *= 2
	end
end

local function cloneDuptableSeed(len: number): { [unknown]: unknown }
	if len <= 0 then
		return {}
	end
	local bucket = 1
	while bucket < len and bucket < 256 do
		bucket *= 2
	end
	return table.clone(DUPTABLE_SEEDS[bucket])
end

local function isPlainTable(v: any): boolean
	return type(v) == "table" and getmetatable(v) == nil
end
local function isIntRange(v: any, lo: number, hi: number): boolean
	return type(v) == "number" and v >= lo and v <= hi and math.floor(v) == v
end
@native
local function isScalarTag(kt: any): boolean
	return type(kt) == "number" and kt >= 0 and kt < 16 and buffer.readu8(SCALAR_TAG_BUF, kt) ~= 0
end
local function isValidVectorConstant(v: any): boolean
	return isPlainTable(v)
		and type(v[1]) == "number"
		and type(v[2]) == "number"
		and type(v[3]) == "number"
		and (v[4] == nil or type(v[4]) == "number")
end

local function isValidProtoHeader(p: any): boolean
	if not isPlainTable(p) then
		return false
	end
	local maxstack, numparams, nups, ld, lg = p.maxstacksize, p.numparams, p.nups, p.linedefined, p.linegaplog2
	if
		not (
			isIntRange(maxstack, 0, 255)
			and isIntRange(numparams, 0, maxstack)
			and isIntRange(nups, 0, 255)
			and (p.isvararg == nil or type(p.isvararg) == "boolean")
			and (p.flags == nil or isIntRange(p.flags, 0, 255))
			and (ld == nil or (type(ld) == "number" and ld >= 0 and ld < math.huge and math.floor(ld) == ld))
			and (p.debugname == nil or type(p.debugname) == "string")
			and (p.lineData == nil or type(p.lineData) == "string")
			and (p.typeinfo == nil or type(p.typeinfo) == "string")
			and (p.locvars == nil or isPlainTable(p.locvars))
			and (p.upvalues == nil or isPlainTable(p.upvalues))
			and (lg == nil or isIntRange(lg, 0, 31))
			and ((p.lineData == nil) == (lg == nil))
			and isPlainTable(p.code)
			and isPlainTable(p.kTypes)
			and isPlainTable(p.kValues)
			and isPlainTable(p.p)
		)
	then
		return false
	end
	local sc = #p.code
	if
		p.lineData ~= nil
		and #(p.lineData :: string) ~= sc + (if sc > 0 then bit32.rshift(sc - 1, lg :: number) + 1 else 0) * 4
	then
		return false
	end
	if p.locvars ~= nil then
		local nloc = #p.locvars
		for k, lv in p.locvars do
			if
				not isIntRange(k, 1, nloc)
				or not isPlainTable(lv)
				or (lv.varname ~= nil and type(lv.varname) ~= "string")
				or not isIntRange(lv.startpc, 0, 0xffffffff)
				or not isIntRange(lv.endpc, 0, 0xffffffff)
				or not isIntRange(lv.reg, 0, 255)
			then
				return false
			end
		end
	end
	if p.upvalues ~= nil then
		for k, uv in p.upvalues do
			if not isIntRange(k, 1, nups) or type(uv) ~= "string" then
				return false
			end
		end
	end
	return true
end

local function verifyImportId(
	iid: number,
	sizek: number,
	kTypes: { number },
	kValues: { any }?,
	oobMsg: string,
	strMsg: string
): string?
	local cnt, id0, id1, id2 = BytecodeCodec.decomposeImportId(iid)
	if cnt < 1 or cnt > 3 then
		return oobMsg
	end
	for p = 1, cnt do
		local id = if p == 1 then id0 elseif p == 2 then id1 else id2
		if id < 0 or id >= sizek then
			return oobMsg
		elseif kTypes[id + 1] ~= LBC_CONSTANT_STRING or (kValues ~= nil and type(kValues[id + 1]) ~= "string") then
			return strMsg
		end
	end
	return nil
end

local function verifyProtoConstantsAndChildren(proto: Proto, protos: { Proto }): string?
	local kTypes, kValues, pList = proto.kTypes, proto.kValues, proto.p
	local sizek, nprotos = #kTypes, #protos
	for i = 1, #pList do
		if not isIntRange(pList[i], 0, nprotos - 1) then
			return "child proto id out of bounds"
		end
	end
	for ki = 1, sizek do
		local kt, kv = kTypes[ki], kValues[ki]
		if kt == LBC_CONSTANT_NIL then
			if kv ~= nil then
				return "invalid nil constant"
			end
		elseif kt == LBC_CONSTANT_BOOLEAN or kt == LBC_CONSTANT_NUMBER or kt == LBC_CONSTANT_STRING then
			local want = if kt == LBC_CONSTANT_BOOLEAN
				then "boolean"
				elseif kt == LBC_CONSTANT_NUMBER then "number"
				else "string"
			if type(kv) ~= want then
				return "invalid " .. want .. " constant"
			end
		elseif kt == LBC_CONSTANT_CLOSURE then
			if not isIntRange(kv, 0, nprotos - 1) then
				return "closure constant proto id out of bounds"
			end
		elseif kt == LBC_CONSTANT_VECTOR or kt == LBC_CONSTANT_VECTORD then
			if not isValidVectorConstant(kv) then
				return "invalid vector constant"
			end
		elseif kt == LBC_CONSTANT_IMPORT then
			if type(kv) ~= "number" then
				return "invalid import constant"
			end
			local impErr = verifyImportId(
				kv,
				sizek,
				kTypes,
				kValues,
				"import constant index out of bounds",
				"import constant piece must be string"
			)
			if impErr ~= nil then
				return impErr
			end
		elseif kt == LBC_CONSTANT_TABLE or kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS then
			local withConsts = kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS
			if not isPlainTable(kv) or not isPlainTable(kv.keys) or (withConsts and not isPlainTable(kv.constants)) then
				return "invalid table constant"
			end
			local keys, consts, len = kv.keys, kv.constants, kv.length
			if not isIntRange(len, 0, #keys) or (withConsts and len > #consts) then
				return "invalid table constant"
			end
			for m = 1, len do
				local kid = keys[m]
				if not isIntRange(kid, 0, sizek - 1) then
					return if withConsts
						then "table constant index out of bounds"
						else "table constant key index out of bounds"
				end
				if withConsts then
					local cid = consts[m]
					if not isIntRange(cid, -1, sizek - 1) then
						return "table constant index out of bounds"
					elseif cid >= 0 and not isScalarTag(kTypes[cid + 1]) then
						return "invalid table constant value type"
					end
				end
				local kdt, kdv = kTypes[(kid :: number) + 1], kValues[(kid :: number) + 1]
				if kdt == nil or kdt == LBC_CONSTANT_NIL then
					return "table constant key cannot be nil"
				elseif not isScalarTag(kdt) then
					return "table constant key must be scalar"
				elseif kdt == LBC_CONSTANT_NUMBER and (type(kdv) ~= "number" or kdv ~= kdv) then
					return "table constant key cannot be NaN"
				elseif kdt == LBC_CONSTANT_VECTOR or kdt == LBC_CONSTANT_VECTORD then
					if not isValidVectorConstant(kdv) then
						return "invalid vector constant"
					elseif
						kdv[1] ~= kdv[1]
						or kdv[2] ~= kdv[2]
						or kdv[3] ~= kdv[3]
						or (kdv[4] ~= nil and kdv[4] ~= kdv[4])
					then
						return "table constant key cannot be NaN"
					end
				end
			end
		elseif kt == LBC_CONSTANT_CLASS_SHAPE then
			if
				not isPlainTable(kv)
				or not isPlainTable(kv.propertyNames)
				or not isPlainTable(kv.methodNames)
				or not isIntRange(kv.className, 0, sizek - 1)
				or kTypes[(kv.className :: number) + 1] ~= LBC_CONSTANT_STRING
				or (kv.numPrivateInstanceProps ~= nil and not isIntRange(kv.numPrivateInstanceProps, 0, 255))
				or (kv.numPrivateStaticProps ~= nil and not isIntRange(kv.numPrivateStaticProps, 0, 255))
			then
				return "invalid class shape constant"
			end
			for _, list in { kv.propertyNames, kv.methodNames } do
				for m = 1, #list do
					local id = list[m]
					if not isIntRange(id, 0, sizek - 1) or kTypes[(id :: number) + 1] ~= LBC_CONSTANT_STRING then
						return "invalid class shape constant"
					end
				end
			end
		else
			return "invalid constant entry"
		end
	end
	return nil
end

local scratchBuf, jumpTargetsBuf, scratchCap = buffer.create(1024), buffer.create(1024), 1024
local pendingTargets: { number }, fuseCandidates: { number } = {}, {}
@native
local function ensureScratch(clen: number, clearJumpBuf: boolean): (buffer, buffer)
	local need = clen + 1
	if need > scratchCap then
		while scratchCap < need do
			scratchCap *= 2
		end
		scratchBuf, jumpTargetsBuf = buffer.create(scratchCap), buffer.create(scratchCap)
	end
	buffer.fill(scratchBuf, 0, 0, need)
	if clearJumpBuf then
		buffer.fill(jumpTargetsBuf, 0, 0, need)
	end
	return scratchBuf, jumpTargetsBuf
end
@native
local function predecodeBaseConstants(proto: Proto): ({ [number]: any }, { number }?)
	local kTypes, kValues = proto.kTypes, proto.kValues
	local sizek, hasComposite = #kTypes, false
	local kv: { [number]: any }, importIndices: { number }? = table.create(sizek), nil
	local vecCreate: ((number, number, number, number?) -> any)? = if vector then vector.create :: any else nil
	for ki = 1, sizek do
		local kt = kTypes[ki]
		if kt == LBC_CONSTANT_BOOLEAN or kt == LBC_CONSTANT_NUMBER or kt == LBC_CONSTANT_STRING then
			kv[ki] = kValues[ki]
		elseif kt == LBC_CONSTANT_VECTOR or kt == LBC_CONSTANT_VECTORD then
			local v = kValues[ki]
			kv[ki] = if vecCreate == nil
				then v
				elseif v[4] ~= nil then vecCreate(v[1], v[2], v[3], v[4])
				else vecCreate(v[1], v[2], v[3])
		elseif kt == LBC_CONSTANT_IMPORT then
			importIndices = importIndices or {}
			(importIndices :: { number })[#(importIndices :: { number }) + 1] = ki
		elseif kt == LBC_CONSTANT_TABLE or kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS then
			hasComposite = true
		end
	end
	if not hasComposite then
		return kv, importIndices
	end
	for ki = 1, sizek do
		local kt = kTypes[ki]
		if kt ~= LBC_CONSTANT_TABLE and kt ~= LBC_CONSTANT_TABLE_WITH_CONSTANTS then
			continue
		end
		local c = kValues[ki]
		local tmpl, keys = cloneDuptableSeed(c.length), c.keys
		for m = 1, c.length do
			local k = kv[keys[m] + 1]
			if k ~= nil then
				tmpl[k] = true
			end
		end
		table.clear(tmpl)
		if kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS then
			for m = 1, c.length do
				local cid, k = c.constants[m], kv[keys[m] + 1]
				if cid >= 0 and k ~= nil then
					tmpl[k] = kv[cid + 1]
				end
			end
		end
		kv[ki] = table.freeze(tmpl)
	end
	return kv, importIndices
end

@native
local function resolveDirectConstants(proto: Proto, env: { [any]: any }, safeRootsMask: number): { [number]: any }
	local kTypes = proto.kTypes
	local sizek = #kTypes
	local needsTransform = false
	for ki = 1, sizek do
		local kt = kTypes[ki]
		if
			kt == LBC_CONSTANT_VECTOR
			or kt == LBC_CONSTANT_VECTORD
			or kt == LBC_CONSTANT_IMPORT
			or kt == LBC_CONSTANT_TABLE
			or kt == LBC_CONSTANT_TABLE_WITH_CONSTANTS
		then
			needsTransform = true
			break
		end
	end
	if not needsTransform then
		return proto.kValues
	end
	local kv, importIndices = predecodeBaseConstants(proto)
	if importIndices ~= nil and safeRootsMask ~= 0 then
		local kValues = proto.kValues
		for _, ki in importIndices do
			kv[ki] = RuntimeEnv.resolveImportConstant(proto, env, kValues[ki], safeRootsMask)
		end
	end
	return kv
end

@native
local function canInlineFastcall(op: number, bfid: number, callB: number, callNresults: number): boolean
	return callNresults == 1
		and (
			(
				op == LOP_FASTCALL1
				and ((callB == 2 and INLINE_FC1_ARR[bfid + 1]) or (callB == 0 and bfid == Builtins.LBF_SELECT_VARARG))
			)
			or ((op == LOP_FASTCALL2 or op == LOP_FASTCALL2K) and callB == 3 and INLINE_FC2_ARR[bfid + 1])
			or (op == LOP_FASTCALL3 and callB == 4 and bfid == Builtins.LBF_STRING_SUB)
		)
end

local function resolveVectorFastcallImport(
	pcode: { number },
	nextPc: number,
	callPc: number,
	ra: number,
	kValues: { any },
	baseHandler: Fastcalls.FastcallHandler?,
	baseRootBit: number
): (Fastcalls.FastcallHandler?, number)
	local targetImpPc, cur = callPc - 2, nextPc
	if targetImpPc < nextPc then
		return nil, baseRootBit
	end
	while cur < targetImpPc and type(pcode[cur]) == "number" do
		cur += if TWO_WORD_OP_ARR[bit32.band(pcode[cur], 0xff) + 1] then 2 else 1
	end
	local impInsn, auxImp = pcode[targetImpPc], pcode[targetImpPc + 1]
	if
		cur == targetImpPc
		and type(impInsn) == "number"
		and type(auxImp) == "number"
		and bit32.band(impInsn, 0xff) == LOP_GETIMPORT
		and bit32.band(bit32.rshift(impInsn, 8), 0xff) == ra - 1
	then
		local cnt, id0, id1 = BytecodeCodec.decomposeImportId(auxImp)
		if cnt == 2 and id0 >= 0 and id1 >= 0 then
			local rootName, memName = kValues[id0 + 1], kValues[id1 + 1]
			if rootName == "Vector3" and memName == "new" then
				return baseHandler, ROOT_BITS.Vector3
			elseif rootName == "vector" and memName == "create" then
				return baseHandler, baseRootBit
			end
		end
	end
	return nil, baseRootBit
end

local function resolveFastcallDesc(pcode: { number }, ci: number, kValues: { any }): FastcallDesc?
	local insn = pcode[ci]
	local op = bit32.band(insn, 0xff)
	local aRaw = bit32.band(bit32.rshift(insn, 8), 0xff)
	local cRaw = bit32.rshift(insn, 24)
	local callPc = ci + 1 + cRaw
	local callInsn = pcode[callPc]
	if type(callInsn) ~= "number" then
		return nil
	end
	local ra = bit32.band(bit32.rshift(callInsn, 8), 0xff) + 1
	local callB = bit32.band(bit32.rshift(callInsn, 16), 0xff)
	local callNresults = bit32.rshift(callInsn, 24) - 1
	local afterCallPc = callPc + (if bit32.band(callInsn, 0xff) == LOP_CALLFB then 2 else 1)
	local nextCi = ci + (if TWO_WORD_OP_ARR[op + 1] then 2 else 1)
	local handler: Fastcalls.FastcallHandler?, rootBit = FASTCALL_HANDLERS[aRaw], BUILTIN_ROOT_BIT[aRaw] or 0
	if aRaw == Builtins.LBF_VECTOR then
		handler, rootBit = resolveVectorFastcallImport(pcode, nextCi, callPc, ra, kValues, handler, rootBit)
	end
	return {
		bfid = aRaw,
		ra = ra,
		callB = callB,
		callNresults = callNresults,
		callPc = callPc,
		afterCallPc = afterCallPc,
		handler = handler,
		rootBit = rootBit,
	}
end

@native
local function computeNeedsZero(
	pcode: { number },
	clen: number,
	numparams: number,
	maxstack: number,
	hasOpenTop: boolean,
	jTargetsBuf: buffer
): boolean
	if hasOpenTop or maxstack > 31 then
		return true
	end
	local domWritten = if numparams > 0 then bit32.lshift(1, numparams) - 1 else 0
	local written, inEntry, ci = domWritten, true, 1
	while ci <= clen do
		if buffer.readu8(jTargetsBuf, ci) ~= 0 then
			inEntry, written = false, domWritten
		end
		local insn = pcode[ci]
		local op, a, b, c =
			bit32.band(insn, 0xff),
			bit32.band(bit32.rshift(insn, 8), 0xff),
			bit32.band(bit32.rshift(insn, 16), 0xff),
			bit32.rshift(insn, 24)
		local mode = buffer.readu8(OP_NZ_MODE, op)
		if mode == 0 then
			return true
		elseif mode < 32 then
			if
				(bit32.btest(mode, 1) and not bit32.btest(written, bit32.lshift(1, a)))
				or (bit32.btest(mode, 2) and not bit32.btest(written, bit32.lshift(1, b)))
				or (bit32.btest(mode, 4) and not bit32.btest(written, bit32.lshift(1, c)))
			then
				return true
			end
			if bit32.btest(mode, 8) then
				written = bit32.bor(written, bit32.lshift(1, a))
			end
			if bit32.btest(mode, 16) then
				inEntry = false
			end
		elseif mode == 32 then
			if c ~= 0 then
				inEntry = false
			end
			written = bit32.bor(written, bit32.lshift(1, a))
		elseif mode == 64 then
			if not bit32.btest(written, bit32.lshift(1, b)) then
				return true
			end
			written = bit32.bor(written, bit32.lshift(1, a), bit32.lshift(1, a + 1))
		elseif mode == 96 then
			if b == 0 or c == 0 then
				return true
			end
			local rMask = bit32.lshift(bit32.lshift(1, b) - 1, a)
			if bit32.band(written, rMask) ~= rMask then
				return true
			end
			if c > 1 then
				written = bit32.bor(written, bit32.lshift(bit32.lshift(1, c - 1) - 1, a))
			end
		elseif mode == 128 then
			local rMask = if b > 1 then bit32.lshift(bit32.lshift(1, b - 1) - 1, a) else 0
			if b == 0 or bit32.band(written, rMask) ~= rMask then
				return true
			end
			inEntry = false
		elseif mode == 160 then
			if
				not bit32.btest(written, bit32.lshift(1, a))
				or not bit32.btest(written, bit32.lshift(1, bit32.band(pcode[ci + 1], 0xff)))
			then
				return true
			end
			inEntry = false
		elseif mode == 192 then
			local rMask = bit32.lshift(7, a)
			if bit32.band(written, rMask) ~= rMask then
				return true
			end
			inEntry = false
		end
		if inEntry then
			domWritten = written
		end
		ci += if TWO_WORD_OP_ARR[op + 1] then 2 else 1
	end
	return false
end

local nzEdgeBuf = buffer.create(128 * 4)

@native
local function computeNeedsZeroForDirect(
	pcode: { number },
	clen: number,
	numparams: number,
	maxstack: number,
	hasOpenTop: boolean,
	jumpTargets: { [number]: boolean },
	noBackJump: boolean?
): boolean
	if maxstack > 31 then
		return true
	end
	local domWritten = if numparams > 0 then bit32.lshift(1, numparams) - 1 else 0
	local useDag = noBackJump == true and clen <= 127
	if useDag then
		buffer.fill(nzEdgeBuf, 0, 0xff, (clen + 1) * 4)
	end
	local written, inEntry, reachable, openBase, ci = domWritten, true, true, -1, 1
	while ci <= clen do
		if jumpTargets[ci] then
			inEntry = false
			openBase = -1
			if useDag then
				local incoming = buffer.readu32(nzEdgeBuf, ci * 4)
				if reachable then
					written = bit32.band(written, incoming)
				else
					written = if incoming == 0xffffffff then domWritten else incoming
				end
				reachable = true
			else
				written = domWritten
			end
		end
		local insn = pcode[ci]
		local op, a, b, c =
			bit32.band(insn, 0xff),
			bit32.band(bit32.rshift(insn, 8), 0xff),
			bit32.band(bit32.rshift(insn, 16), 0xff),
			bit32.rshift(insn, 24)
		local mode = buffer.readu8(OP_NZ_MODE, op)
		if mode ~= 96 and mode ~= 128 then
			openBase = -1
		end
		if mode == 0 then
			return true
		elseif mode < 32 then
			if
				(bit32.btest(mode, 1) and not bit32.btest(written, bit32.lshift(1, a)))
				or (bit32.btest(mode, 2) and not bit32.btest(written, bit32.lshift(1, b)))
				or (bit32.btest(mode, 4) and not bit32.btest(written, bit32.lshift(1, c)))
			then
				return true
			end
			if bit32.btest(mode, 8) then
				written = bit32.bor(written, bit32.lshift(1, a))
			end
			if bit32.btest(mode, 16) then
				inEntry = false
				if useDag then
					local tgt: number
					if op == Opcodes.LOP_JUMPX then
						local eRaw = bit32.rshift(insn, 8)
						tgt = ci + 1 + (if eRaw >= 0x800000 then eRaw - 0x1000000 else eRaw)
					else
						local dRaw = bit32.rshift(insn, 16)
						tgt = ci + 1 + (if dRaw >= 0x8000 then dRaw - 0x10000 else dRaw)
					end
					if tgt >= 1 and tgt <= clen then
						local off = tgt * 4
						buffer.writeu32(nzEdgeBuf, off, bit32.band(buffer.readu32(nzEdgeBuf, off), written))
					end
					if op == Opcodes.LOP_JUMP or op == Opcodes.LOP_JUMPX then
						reachable = false
					end
				end
			end
		elseif mode == 32 then
			written = bit32.bor(written, bit32.lshift(1, a))
			if c ~= 0 then
				inEntry = false
				if useDag then
					local tgt = ci + 1 + c
					if tgt <= clen then
						local off = tgt * 4
						buffer.writeu32(nzEdgeBuf, off, bit32.band(buffer.readu32(nzEdgeBuf, off), written))
					end
					reachable = false
				end
			end
		elseif mode == 64 then
			if not bit32.btest(written, bit32.lshift(1, b)) then
				return true
			end
			written = bit32.bor(written, bit32.lshift(1, a), bit32.lshift(1, a + 1))
		elseif mode == 96 then
			if b == 0 then
				if openBase < a then
					return true
				end
				if openBase > a then
					local rMask = bit32.lshift(bit32.lshift(1, openBase - a) - 1, a)
					if bit32.band(written, rMask) ~= rMask then
						return true
					end
				end
			else
				local rMask = bit32.lshift(bit32.lshift(1, b) - 1, a)
				if bit32.band(written, rMask) ~= rMask then
					return true
				end
			end
			if c == 0 then
				openBase = a
			else
				openBase = -1
				if c > 1 then
					written = bit32.bor(written, bit32.lshift(bit32.lshift(1, c - 1) - 1, a))
				end
			end
		elseif mode == 128 then
			if b == 0 then
				if openBase < a then
					return true
				end
				if openBase > a then
					local rMask = bit32.lshift(bit32.lshift(1, openBase - a) - 1, a)
					if bit32.band(written, rMask) ~= rMask then
						return true
					end
				end
			else
				local rMask = if b > 1 then bit32.lshift(bit32.lshift(1, b - 1) - 1, a) else 0
				if bit32.band(written, rMask) ~= rMask then
					return true
				end
			end
			openBase = -1
			inEntry = false
			reachable = false
		elseif mode == 160 then
			if
				not bit32.btest(written, bit32.lshift(1, a))
				or not bit32.btest(written, bit32.lshift(1, bit32.band(pcode[ci + 1], 0xff)))
			then
				return true
			end
			inEntry = false
			if useDag then
				local dRaw = bit32.rshift(insn, 16)
				local tgt = ci + 1 + (if dRaw >= 0x8000 then dRaw - 0x10000 else dRaw)
				if tgt >= 1 and tgt <= clen then
					local off = tgt * 4
					buffer.writeu32(nzEdgeBuf, off, bit32.band(buffer.readu32(nzEdgeBuf, off), written))
				end
			end
		elseif mode == 192 then
			local rMask = bit32.lshift(7, a)
			if bit32.band(written, rMask) ~= rMask then
				return true
			end
			inEntry = false
			if useDag then
				local dRaw = bit32.rshift(insn, 16)
				local tgt = ci + 1 + (if dRaw >= 0x8000 then dRaw - 0x10000 else dRaw)
				if tgt >= 1 and tgt <= clen then
					local off = tgt * 4
					buffer.writeu32(nzEdgeBuf, off, bit32.band(buffer.readu32(nzEdgeBuf, off), written))
				end
			end
		end
		if inEntry then
			domWritten = written
		end
		ci += if TWO_WORD_OP_ARR[op + 1] then 2 else 1
	end
	return false
end

export type DirectModuleInfo = {
	canUse: boolean,
	mutatesStdRoot: boolean,
	usesUnderscoreG: boolean,
	readsNonStdGlobal: boolean,
	usesMath: boolean,
	usedStdRoots: { string },
	selfCapturedProtos: { [number]: boolean },
}

type DirectInfoAcc = {
	usesIntrospection: boolean,
	usesCoroutine: boolean,
	usesSetmetatable: boolean,
	mutatesStdRoot: boolean,
	usesUnderscoreG: boolean,
	readsNonStdGlobal: boolean,
	usesMath: boolean,
	usedRootsSet: { [string]: boolean }?,
	usedStdRoots: { string }?,
	selfCapturedProtos: { [number]: boolean }?,
}

type UpvalWriteState = {
	written: { [number]: { [number]: boolean } },
	valCaps: { number },
	upvalEdges: { number },
	refCaps: { number }?,
	setupvalWrites: { number }?,
}
type ProtoUpvalScan = {
	writes: { [number]: boolean }?,
	edges: { number }?,
}
local EMPTY_UPVAL_SCAN: ProtoUpvalScan = table.freeze({} :: any)

local function scanProtoUpvalInfo(p: Proto, protos: { Proto }, isFromBin: boolean): ProtoUpvalScan
	local pcode = p.code
	if type(pcode) ~= "table" then
		return EMPTY_UPVAL_SCAN
	end
	local clen = #pcode
	local pList, kTypes, kValues = p.p, p.kTypes, p.kValues
	local sizep = if type(pList) == "table" then #pList else 0
	local sizek = if type(kTypes) == "table" and type(kValues) == "table" then #kTypes else 0
	local nprotos = #protos
	local LCT_UPVAL = Captures.LCT_UPVAL
	local writes: { [number]: boolean }? = nil
	local edges: { number }? = nil
	local ci = 1
	while ci <= clen do
		local insn = pcode[ci]
		if not isFromBin and not isIntRange(insn, 0, 0xffffffff) then
			break
		end
		local op = bit32.band(insn, 0xff)
		if op == LOP_SETUPVAL then
			local bRaw = bit32.band(bit32.rshift(insn, 16), 0xff)
			if writes == nil then
				writes = {}
			end
			(writes :: { [number]: boolean })[bRaw] = true
			ci += 1
		elseif op == LOP_NEWCLOSURE or op == LOP_DUPCLOSURE then
			local dRaw = bit32.rshift(insn, 16)
			if dRaw >= 32768 then
				dRaw -= 65536
			end
			local childFid: any = nil
			if op == LOP_DUPCLOSURE then
				if dRaw >= 0 and dRaw < sizek and kTypes[dRaw + 1] == LBC_CONSTANT_CLOSURE then
					childFid = kValues[dRaw + 1]
				end
			elseif dRaw >= 0 and dRaw < sizep then
				childFid = pList[dRaw + 1]
			end
			local childProto = if isIntRange(childFid, 0, nprotos - 1) then protos[(childFid :: number) + 1] else nil
			if
				childProto ~= nil
				and type(childProto.nups) == "number"
				and childProto.nups >= 0
				and ci + childProto.nups <= clen
			then
				local cnups = childProto.nups
				local childIdx = (childFid :: number) + 1
				for ui = 1, cnups do
					local capInsn = pcode[ci + ui]
					if
						(isFromBin or isIntRange(capInsn, 0, 0xffffffff))
						and bit32.band(capInsn, 0xff) == LOP_CAPTURE
					then
						local capA = bit32.band(bit32.rshift(capInsn, 8), 0xff)
						if capA == LCT_UPVAL then
							local capB = bit32.band(bit32.rshift(capInsn, 16), 0xff)
							if edges == nil then
								edges = {}
							end
							local e = edges :: { number }
							local n = #e
							e[n + 1], e[n + 2], e[n + 3] = capB, childIdx, ui - 1
						end
					end
				end
				ci += 1 + cnups
			else
				ci += 1
			end
		else
			ci += if TWO_WORD_OP_ARR[op + 1] then 2 else 1
		end
	end
	return { writes = writes, edges = edges }
end

local function isUpvalWrittenTransitive(
	protos: { Proto },
	startProtoIdx: number,
	startSlot: number,
	isFromBin: boolean,
	scanCache: { [number]: ProtoUpvalScan }
): boolean
	local visited: { [number]: boolean } = { [startProtoIdx * 256 + startSlot] = true }
	local stackP: { number } = { startProtoIdx }
	local stackS: { number } = { startSlot }
	local top = 1
	while top > 0 do
		local pIdx, slot = stackP[top], stackS[top]
		top -= 1
		local cached = scanCache[pIdx]
		local info: ProtoUpvalScan
		if cached == nil then
			local p = protos[pIdx]
			info = if p ~= nil then scanProtoUpvalInfo(p, protos, isFromBin) else EMPTY_UPVAL_SCAN
			scanCache[pIdx] = info
		else
			info = cached
		end
		local writes = info.writes
		if writes ~= nil and writes[slot] then
			return true
		end
		local edges = info.edges
		if edges ~= nil then
			for i = 1, #edges, 3 do
				if edges[i] == slot then
					local cIdx, cSlot = edges[i + 1], edges[i + 2]
					local key = cIdx * 256 + cSlot
					if not visited[key] then
						visited[key] = true
						top += 1
						stackP[top], stackS[top] = cIdx, cSlot
					end
				end
			end
		end
	end
	return false
end

@native
local function scanProto(
	proto: Proto,
	protos: { Proto }?,
	fromBinary: boolean?,
	doVerify: boolean,
	doPredecode: boolean,
	upvalState: UpvalWriteState?,
	directInfoAcc: DirectInfoAcc?
): (ProtoTemplate?, string?)
	local maxstack, nups, kTypes, kValues, pList, pcode =
		proto.maxstacksize, proto.nups, proto.kTypes, proto.kValues, proto.p, proto.code
	local sizek, sizep, clen = #kTypes, #pList, #pcode
	if doVerify then
		if clen <= 0 then
			return nil, "empty proto code"
		elseif not fromBinary then
			local constErr = verifyProtoConstantsAndChildren(proto, protos :: { Proto })
			if constErr then
				return nil, constErr
			end
		end
	end
	local trackDirect = directInfoAcc ~= nil and not directInfoAcc.usesIntrospection
	if trackDirect then
		local acc = directInfoAcc :: DirectInfoAcc
		for ki = 1, sizek do
			if kTypes[ki] == LBC_CONSTANT_STRING then
				local ks = kValues[ki]
				if ks == "getfenv" or ks == "setfenv" or ks == "debug" or ks == "newproxy" then
					acc.usesIntrospection = true
					trackDirect = false
					break
				elseif ks == "coroutine" then
					acc.usesCoroutine = true
				elseif ks == "setmetatable" then
					acc.usesSetmetatable = true
				elseif ks == "_G" then
					acc.usesUnderscoreG = true
				elseif ks == "math" then
					acc.usesMath = true
				end
			end
		end
		if trackDirect and acc.usesCoroutine and acc.usesSetmetatable then
			acc.usesIntrospection = true
			trackDirect = false
		end
	end
	local insnStartsBuf, jTargetsBuf = ensureScratch(clen, doPredecode)
	local pend, fuseCands, npend, nFuse = pendingTargets, fuseCandidates, 0, 0
	local opMeta, regMaskBuf, scalarBuf = OP_VERIFY_META, OP_REG_MASK, SCALAR_TAG_BUF
	local LCT_VAL, LCT_REF, LCT_UPVAL, isFromBin =
		Captures.LCT_VAL, Captures.LCT_REF, Captures.LCT_UPVAL, fromBinary == true

	local ops: { number }, argA: { number }, argB: { number }, argC: { number }, argD: { number }, auxVal: { [number]: any } =
		nil :: any, nil :: any, nil :: any, nil :: any, nil :: any, nil :: any
	local kv: { [number]: any }, importIndices: { number }? = nil :: any, nil
	if doPredecode then
		ops, argA, argB, argC, argD, auxVal =
			table.create(clen, 0),
			table.create(clen, 0),
			table.create(clen, 0),
			table.create(clen, 0),
			table.create(clen, 0),
			table.create(clen)
		kv, importIndices = predecodeBaseConstants(proto)
	end
	local fcInfo: { [number]: FastcallDesc }?, fcRa: { [number]: number }?, hasOpenTop = nil, nil, false
	local fornLoops: { number }? = nil
	local upvalScanCache: { [number]: ProtoUpvalScan }? = nil

	local ci, lastInsnCi = 1, 1
	while ci <= clen do
		local insn = pcode[ci]
		if doVerify and not isFromBin and not isIntRange(insn, 0, 0xffffffff) then
			return nil, "invalid instruction"
		end
		local op = bit32.band(insn, 0xff)
		local meta = buffer.readu8(opMeta, op)
		local kind = bit32.band(meta, OP_KIND_MASK)
		if doVerify and kind == 0 then
			if CLASS_OPCODE_ARR[op + 1] then
				return nil, "unsupported experimental class bytecode (v100)"
			end
			return nil,
				if op == LOP_CAPTURE
					then "unexpected standalone LOP_CAPTURE"
					else "unsupported opcode: " .. tostring(op)
		end

		local isTwoWord, aux = meta >= OP_FLAG_TWOWORD, 0
		if isTwoWord then
			if doVerify and ci + 1 > clen then
				return nil, "truncated two-word instruction"
			end
			aux = pcode[ci + 1] or 0
			if doVerify and not isFromBin and not isIntRange(aux, 0, 0xffffffff) then
				return nil, "invalid instruction aux word"
			end
		end
		local nextCi = ci + (if isTwoWord then 2 else 1)
		if doVerify then
			buffer.writeu8(insnStartsBuf, ci, 1)
			lastInsnCi = ci
		end
		local aRaw, bRaw, cRaw, u =
			bit32.band(bit32.rshift(insn, 8), 0xff),
			bit32.band(bit32.rshift(insn, 16), 0xff),
			bit32.rshift(insn, 24),
			bit32.rshift(insn, 16)
		local dRaw = if u >= 0x8000 then u - 0x10000 else u

		if doVerify then
			local rm = buffer.readu8(regMaskBuf, op)
			if
				(rm == 1 and aRaw >= maxstack)
				or (rm == 2 and (aRaw >= maxstack or bRaw >= maxstack))
				or (rm == 3 and (aRaw >= maxstack or bRaw >= maxstack or cRaw >= maxstack))
				or (rm == 4 and (aRaw >= maxstack or cRaw >= maxstack))
				or (rm == 5 and (aRaw + 1 >= maxstack or bRaw >= maxstack))
			then
				return nil, "register out of bounds"
			elseif rm == 6 and aRaw + 2 >= maxstack then
				return nil, "for-loop register out of bounds"
			end
		end
		if doPredecode then
			ops[ci], argA[ci], argB[ci], argC[ci], argD[ci] = RAW_TO_VOP[op + 1], aRaw + 1, bRaw + 1, cRaw + 1, dRaw
		end
		if bit32.band(meta, OP_FLAG_JUMPD) ~= 0 or kind == VK_JUMPX then
			local e = bit32.rshift(insn, 8)
			local target = ci + 1 + (if kind == VK_JUMPX then (if e >= 0x800000 then e - 0x1000000 else e) else dRaw)
			if doVerify then
				local isForgPrep = op == LOP_FORGPREP or op == LOP_FORGPREP_INEXT or op == LOP_FORGPREP_NEXT
				if target < 1 or target > clen then
					return nil, "jump target out of bounds"
				elseif isForgPrep and target <= ci then
					return nil, "FORGPREP target must jump forward to FORGLOOP"
				elseif target <= ci then
					if buffer.readu8(insnStartsBuf, target) == 0 then
						return nil, "misaligned jump target"
					end
				else
					npend += 1
					pend[npend] = if isForgPrep then target + 0x80000000 else target
				end
			end
			if doPredecode then
				argD[ci] = target
				if target >= 1 and target <= clen then
					buffer.writeu8(jTargetsBuf, target, 1)
				end
				if op == LOP_FORNLOOP then
					fornLoops = fornLoops or {}
					table.insert(fornLoops :: { number }, ci)
				end
			end
		end

		if kind == VK_PLAIN then
			if trackDirect and op == LOP_COVERAGE then
				(directInfoAcc :: DirectInfoAcc).usesIntrospection = true
				trackDirect = false
			end
			if doPredecode and op == Opcodes.LOP_GETTABLE then
				nFuse += 1
				fuseCands[nFuse] = ci
			end
		elseif kind == VK_FUSE_MISC then
			if doVerify and op == Opcodes.LOP_NEWTABLE and bit32.band(bit32.rshift(insn, 16), 0xff) > 26 then
				return nil, "invalid NEWTABLE hash size exponent"
			end
			if doPredecode then
				if op == Opcodes.LOP_NEWTABLE then
					argD[ci] = if aux > 65536 then 65536 else aux
				elseif op == Opcodes.LOP_JUMPXEQKB then
					auxVal[ci], argC[ci] = bit32.band(aux, 1) ~= 0, if bit32.band(aux, 0x80000000) ~= 0 then 1 else 0
				elseif op == Opcodes.LOP_JUMPXEQKNIL then
					argC[ci] = if bit32.band(aux, 0x80000000) ~= 0 then 1 else 0
				elseif op == Opcodes.LOP_CMPPROTO then
					auxVal[ci] = aux
				elseif op == Opcodes.LOP_LOADN or op == Opcodes.LOP_ADD then
					nFuse += 1
					fuseCands[nFuse] = ci
				end
			end
		elseif kind == VK_STR_K then
			local isGlob = op == LOP_GETGLOBAL or op == LOP_SETGLOBAL
			local kidx = if isGlob
				then aux
				elseif
					op == Opcodes.LOP_GETUDATAKS
					or op == Opcodes.LOP_SETUDATAKS
					or op == Opcodes.LOP_NAMECALLUDATA
				then bit32.band(aux, 0xffff)
				else bit32.band(aux, 0xffffff)
			if doVerify then
				if kidx < 0 or kidx >= sizek then
					return nil, "constant index out of bounds"
				elseif kTypes[kidx + 1] ~= LBC_CONSTANT_STRING then
					return nil,
						if isGlob then "global name constant must be string" else "table key constant must be string"
				end
			end
			if trackDirect then
				if op == LOP_GETUDATAKS or op == LOP_SETUDATAKS or op == LOP_NAMECALLUDATA then
					(directInfoAcc :: DirectInfoAcc).usesIntrospection = true
					trackDirect = false
				elseif op == LOP_SETGLOBAL then
					local key = kValues[kidx + 1]
					if
						key ~= nil
						and (SAFE_INVALIDATION_KEYS[key] ~= nil or (type(key) == "string" and ROOT_BITS[key] ~= nil))
					then
						(directInfoAcc :: DirectInfoAcc).mutatesStdRoot = true
					end
				elseif op == LOP_GETGLOBAL then
					local acc = directInfoAcc :: DirectInfoAcc
					local key = kValues[kidx + 1]
					if type(key) == "string" and (ROOT_BITS[key] ~= nil or SAFE_ROOT_VALUES[key] ~= nil) then
						local rset = acc.usedRootsSet
						if rset == nil then
							rset = { [key] = true }
							acc.usedRootsSet = rset
							acc.usedStdRoots = { key }
						elseif not rset[key] then
							rset[key] = true
							local roots = acc.usedStdRoots :: { string }
							roots[#roots + 1] = key
						end
					else
						acc.readsNonStdGlobal = true
					end
				end
			end
			if doPredecode then
				local k = kv[kidx + 1]
				auxVal[ci] = k
				if op == Opcodes.LOP_GETTABLEKS or op == Opcodes.LOP_NAMECALL then
					nFuse += 1
					fuseCands[nFuse] = ci
				elseif op == Opcodes.LOP_SETTABLEKS or op == LOP_SETGLOBAL or op == Opcodes.LOP_SETUDATAKS then
					argC[ci] = if SAFE_INVALIDATION_KEYS[k] ~= nil then 1 else 0
				elseif op == LOP_GETGLOBAL then
					argC[ci] = if k == "_G" then 1 else 0
				end
			end
		elseif kind == VK_NUM_K then
			local kidx = if op == Opcodes.LOP_SUBRK or op == Opcodes.LOP_DIVRK then bRaw else cRaw
			if doVerify then
				if kidx >= sizek then
					return nil, "constant index out of bounds"
				elseif kTypes[kidx + 1] ~= LBC_CONSTANT_NUMBER then
					return nil, "arithmetic K constant must be number"
				end
			end
			if doPredecode then
				auxVal[ci] = kv[kidx + 1]
				if op == Opcodes.LOP_ADDK or op == Opcodes.LOP_MULK then
					nFuse += 1
					fuseCands[nFuse] = ci
				end
			end
		elseif kind == VK_SCALAR_K then
			local kidx = if op == LOP_LOADK then dRaw elseif op == LOP_LOADKX then aux else cRaw
			if doVerify then
				if kidx < 0 or kidx >= sizek then
					return nil, "constant index out of bounds"
				elseif
					kTypes[kidx + 1] < 0
					or kTypes[kidx + 1] >= 16
					or buffer.readu8(scalarBuf, kTypes[kidx + 1]) == 0
				then
					return nil,
						if op == LOP_LOADKX
							then "invalid constant type for LOADKX"
							elseif op == LOP_LOADK then "invalid constant type for LOADK"
							else "invalid scalar constant type"
				end
			end
			if doPredecode then
				if op == LOP_LOADK then
					argD[ci] = kidx + 1
				end
				auxVal[ci] = kv[kidx + 1]
			end
		elseif kind == VK_CALL then
			if
				doVerify and ((bRaw > 1 and aRaw + bRaw - 1 >= maxstack) or (cRaw > 1 and aRaw + cRaw - 2 >= maxstack))
			then
				return nil, "call register out of bounds"
			end
			if doPredecode then
				ops[ci], argB[ci], argC[ci], argD[ci] = VOP.CALL, bRaw, cRaw - 1, nextCi
				if cRaw == 0 then
					hasOpenTop = true
				end
				if isTwoWord then
					auxVal[ci] = aux
				end
			end
		elseif kind == VK_GETIMPORT then
			if doVerify then
				if dRaw < 0 or dRaw >= sizek then
					return nil, "constant index out of bounds"
				elseif kTypes[dRaw + 1] ~= LBC_CONSTANT_IMPORT then
					return nil, "invalid constant type for GETIMPORT"
				end
				local impErr = verifyImportId(
					aux,
					sizek,
					kTypes,
					nil,
					"import aux constant index out of bounds",
					"import aux piece must be string"
				)
				if impErr ~= nil then
					return nil, impErr
				end
			end
			if trackDirect then
				local acc = directInfoAcc :: DirectInfoAcc
				local _, id0 = BytecodeCodec.decomposeImportId(aux)
				local k0 = kValues[id0 + 1]
				if type(k0) == "string" and (ROOT_BITS[k0] ~= nil or SAFE_ROOT_VALUES[k0] ~= nil) then
					local rset = acc.usedRootsSet
					if rset == nil then
						rset = { [k0] = true }
						acc.usedRootsSet = rset
						acc.usedStdRoots = { k0 }
					elseif not rset[k0] then
						rset[k0] = true
						local roots = acc.usedStdRoots :: { string }
						roots[#roots + 1] = k0
					end
				else
					acc.readsNonStdGlobal = true
				end
			end
			if doPredecode then
				argD[ci], auxVal[ci], nFuse = dRaw + 1, aux, nFuse + 1
				fuseCands[nFuse] = ci
			end
		elseif kind == VK_RET_VARARG then
			if doVerify and ((bRaw == 0 and aRaw > maxstack) or (bRaw > 1 and aRaw + bRaw - 2 >= maxstack)) then
				return nil, "register out of bounds"
			end
			if doPredecode then
				argB[ci] = bRaw
				if op == Opcodes.LOP_GETVARARGS and bRaw == 0 then
					hasOpenTop = true
				end
			end
		elseif kind == VK_JUMPIFCMP then
			if doVerify and (aux < 0 or aux >= maxstack) then
				return nil, "register out of bounds"
			elseif doPredecode then
				argC[ci] = aux + 1
			end
		elseif kind == VK_FASTCALL then
			local callPc = ci + 1 + cRaw
			if doVerify then
				if callPc < 1 or callPc > clen then
					return nil, "fastcall target out of bounds"
				end
				npend += 1
				pend[npend] = -callPc
				if
					(op ~= Opcodes.LOP_FASTCALL and bRaw >= maxstack)
					or (op == LOP_FASTCALL2 and (aux < 0 or aux >= maxstack))
					or (
						op == LOP_FASTCALL3
						and (bit32.band(aux, 0xff) >= maxstack or bit32.band(bit32.rshift(aux, 8), 0xff) >= maxstack)
					)
				then
					return nil, "fastcall register out of bounds"
				elseif op == LOP_FASTCALL2K then
					if aux < 0 or aux >= sizek then
						return nil, "fastcall constant index out of bounds"
					elseif not isScalarTag(kTypes[aux + 1]) then
						return nil, "invalid fastcall constant type"
					end
				end
			end
			if doPredecode then
				argA[ci] = aRaw
				if op == LOP_FASTCALL2 then
					argC[ci] = aux + 1
				elseif op == LOP_FASTCALL2K then
					auxVal[ci] = kv[aux + 1]
				elseif op == LOP_FASTCALL3 then
					argC[ci], argB[ci + 1] = bit32.band(aux, 0xff) + 1, bit32.band(bit32.rshift(aux, 8), 0xff) + 1
				end
				if callPc >= 1 and callPc <= clen then
					buffer.writeu8(jTargetsBuf, callPc, 1)
				end
				local callInsn = pcode[callPc]
				if type(callInsn) == "number" then
					local ra, callB, callNresults =
						bit32.band(bit32.rshift(callInsn, 8), 0xff) + 1,
						bit32.band(bit32.rshift(callInsn, 16), 0xff),
						bit32.rshift(callInsn, 24) - 1
					local afterCallPc = callPc + (if bit32.band(callInsn, 0xff) == LOP_CALLFB then 2 else 1)
					local handler: Fastcalls.FastcallHandler?, rootBit =
						FASTCALL_HANDLERS[aRaw], BUILTIN_ROOT_BIT[aRaw] or 0
					if aRaw == Builtins.LBF_VECTOR then
						handler, rootBit =
							resolveVectorFastcallImport(pcode, nextCi, callPc, ra, kValues, handler, rootBit)
					end
					fcInfo = fcInfo or {}
					(fcInfo :: { [number]: FastcallDesc })[ci] = {
						bfid = aRaw,
						ra = ra,
						callB = callB,
						callNresults = callNresults,
						callPc = callPc,
						afterCallPc = afterCallPc,
						handler = handler,
						rootBit = rootBit,
					}
					if canInlineFastcall(op, aRaw, callB, callNresults) then
						fcRa = fcRa or {}
						(fcRa :: { [number]: number })[ci], argD[ci] = ra, afterCallPc
					end
				end
			end
		elseif kind == VK_DUPTABLE then
			if doVerify then
				if dRaw < 0 or dRaw >= sizek then
					return nil, "constant index out of bounds"
				elseif
					kTypes[dRaw + 1] ~= LBC_CONSTANT_TABLE and kTypes[dRaw + 1] ~= LBC_CONSTANT_TABLE_WITH_CONSTANTS
				then
					return nil, "invalid duptable constant"
				end
			end
			if doPredecode then
				argD[ci], auxVal[ci] = dRaw + 1, kv[dRaw + 1]
			end
		elseif kind == VK_NEWCLOSURE or kind == VK_DUPCLOSURE then
			local isDup = kind == VK_DUPCLOSURE
			if doVerify then
				if isDup and (dRaw < 0 or dRaw >= sizek) then
					return nil, "constant index out of bounds"
				elseif isDup and kTypes[dRaw + 1] ~= LBC_CONSTANT_CLOSURE then
					return nil, "invalid closure constant"
				elseif not isDup and (dRaw < 0 or dRaw >= sizep) then
					return nil, "child proto index out of bounds"
				end
			end
			local childFid = if isDup then kValues[dRaw + 1] else pList[dRaw + 1]
			if doPredecode then
				argD[ci] = childFid
			end
			if doVerify then
				local childProto = (protos :: { Proto })[childFid + 1]
				if not childProto or ci + childProto.nups > clen then
					return nil, "invalid child closure"
				end
				for ui = 1, childProto.nups do
					local capCi = ci + ui
					local capInsn = pcode[capCi]
					if
						(not isFromBin and not isIntRange(capInsn, 0, 0xffffffff))
						or bit32.band(capInsn, 0xff) ~= LOP_CAPTURE
					then
						return nil, "expected LOP_CAPTURE after closure instruction"
					end
					local capA, capB =
						bit32.band(bit32.rshift(capInsn, 8), 0xff), bit32.band(bit32.rshift(capInsn, 16), 0xff)
					if isDup and capA == LCT_REF then
						return nil, "DUPCLOSURE cannot capture by reference"
					elseif (capA == LCT_VAL or capA == LCT_REF) and capB >= maxstack then
						return nil, "capture register out of bounds"
					elseif capA == LCT_UPVAL and capB >= nups then
						return nil, "capture upvalue out of bounds"
					elseif capA ~= LCT_VAL and capA ~= LCT_REF and capA ~= LCT_UPVAL then
						return nil, "invalid capture type"
					end
					if capA == LCT_VAL then
						if trackDirect and childProto.nups <= 3 and capB == aRaw then
							local acc = directInfoAcc :: DirectInfoAcc
							local scp = acc.selfCapturedProtos
							if scp == nil then
								scp = { [childProto.id] = true }
								acc.selfCapturedProtos = scp
							else
								scp[childProto.id] = true
							end
						end
						if upvalState ~= nil then
							local vc = upvalState.valCaps
							local n = #vc
							vc[n + 1], vc[n + 2] = childFid + 1, ui - 1
						else
							local cache = upvalScanCache or {}
							upvalScanCache = cache
							if
								isUpvalWrittenTransitive(protos :: { Proto }, childFid + 1, ui - 1, isFromBin, cache)
							then
								return nil, "cannot capture mutated upvalue by value"
							end
						end
					elseif capA == LCT_REF and upvalState ~= nil then
						local rc = upvalState.refCaps
						if rc ~= nil then
							local n = #rc
							rc[n + 1], rc[n + 2] = childProto.id + 1, ui
						end
					elseif capA == LCT_UPVAL and upvalState ~= nil then
						local ue = upvalState.upvalEdges
						local n = #ue
						ue[n + 1], ue[n + 2], ue[n + 3], ue[n + 4] = proto.id + 1, capB, childFid + 1, ui - 1
					end
					if doPredecode then
						ops[capCi], argA[capCi], argB[capCi] = VOP.CAPTURE, capA, capB + 1
					end
				end
				nextCi = ci + 1 + childProto.nups
			end
		elseif kind == VK_UPVAL or kind == VK_CONCAT or kind == VK_CLOSEUPVALS then
			if doVerify then
				if kind == VK_UPVAL then
					if bRaw >= nups then
						return nil, "upvalue index out of bounds"
					elseif op == LOP_SETUPVAL and upvalState ~= nil then
						local pIdx = proto.id + 1
						local pw = upvalState.written[pIdx]
						if pw == nil then
							pw = {}
							upvalState.written[pIdx] = pw
						end
						pw[bRaw] = true
						local sw = upvalState.setupvalWrites
						if sw ~= nil then
							local n = #sw
							sw[n + 1], sw[n + 2] = pIdx, bRaw + 1
						end
					end
				elseif (kind == VK_CONCAT and bRaw >= cRaw) or (kind == VK_CLOSEUPVALS and aRaw > maxstack) then
					return nil, "register out of bounds"
				end
			end
		elseif kind == VK_JUMPXEQK then
			local kidx, isNum = bit32.band(aux, 0xffffff), op == Opcodes.LOP_JUMPXEQKN
			if doVerify then
				if kidx >= sizek then
					return nil, "constant index out of bounds"
				elseif kTypes[kidx + 1] ~= (if isNum then LBC_CONSTANT_NUMBER else LBC_CONSTANT_STRING) then
					return nil,
						if isNum then "JUMPXEQKN constant must be number" else "JUMPXEQKS constant must be string"
				end
			end
			if doPredecode then
				auxVal[ci], argC[ci] = kv[kidx + 1], if bit32.band(aux, 0x80000000) ~= 0 then 1 else 0
			end
		elseif kind == VK_FORGLOOP then
			local nvars = bit32.band(aux, 0xff)
			if doVerify and (nvars < 1 or aRaw + 2 + nvars >= maxstack) then
				return nil, "for-loop register out of bounds"
			elseif doPredecode then
				argC[ci] = nvars
			end
		elseif kind == VK_SETLIST then
			if doVerify and ((cRaw == 0 and bRaw > maxstack) or (cRaw > 1 and bRaw + cRaw - 2 >= maxstack)) then
				return nil, "register out of bounds"
			elseif doPredecode then
				argC[ci], argD[ci] = cRaw, aux
			end
		elseif kind == VK_LOADB or kind == VK_FASTPCALL then
			local target, isPcall = ci + 1 + cRaw, kind == VK_FASTPCALL
			if isPcall or cRaw ~= 0 then
				if doVerify then
					if target < 1 or target > clen then
						return nil, "jump target out of bounds"
					end
					npend += 1
					pend[npend] = if isPcall then target + 0x40000000 else target
				end
				if doPredecode and target >= 1 and target <= clen then
					buffer.writeu8(jTargetsBuf, target, 1)
				end
			end
			if doPredecode then
				if not isPcall then
					argB[ci], argC[ci] = bRaw, target
				elseif type(pcode[target]) == "number" then
					local callInsn = pcode[target]
					argA[ci], argB[ci], argC[ci] =
						aRaw, bit32.band(bit32.rshift(callInsn, 16), 0xff), bit32.rshift(callInsn, 24) - 1
					argD[ci] = target + (if bit32.band(callInsn, 0xff) == LOP_CALLFB then 2 else 1)
					auxVal[ci] = bit32.band(bit32.rshift(callInsn, 8), 0xff) + 1
				end
			end
		elseif doPredecode and op == LOP_CAPTURE then
			ops[ci], argA[ci], argB[ci] = VOP.CAPTURE, aRaw, bRaw + 1
		end
		ci = nextCi
	end

	if doVerify then
		local lastOp = bit32.band(pcode[lastInsnCi], 0xff)
		if
			lastOp ~= Opcodes.LOP_RETURN
			and lastOp ~= Opcodes.LOP_JUMP
			and lastOp ~= Opcodes.LOP_JUMPBACK
			and lastOp ~= Opcodes.LOP_JUMPX
		then
			return nil, "proto does not terminate cleanly"
		end
		for k = 1, npend do
			local t = pend[k]
			local target = if t < 0
				then -t
				elseif t >= 0x80000000 then t - 0x80000000
				elseif t >= 0x40000000 then t - 0x40000000
				else t
			if buffer.readu8(insnStartsBuf, target) == 0 then
				return nil, if t < 0 then "fastcall target is not an instruction boundary" else "misaligned jump target"
			elseif t >= 0x80000000 then
				if bit32.band(pcode[target], 0xff) ~= LOP_FORGLOOP then
					return nil, "FORGPREP target is not FORGLOOP"
				end
			elseif t < 0 or t >= 0x40000000 then
				local callOp = bit32.band(pcode[target], 0xff)
				if callOp ~= LOP_CALL and callOp ~= LOP_CALLFB then
					return nil, if t < 0 then "fastcall target is not CALL" else "fastpcall target is not CALL"
				end
			end
		end
	end
	if not doPredecode then
		return nil, nil
	end

	if fornLoops ~= nil then
		for _, flPc in fornLoops do
			if not isSafeFornLoop(pcode, ops, argA, argB, argC, argD, auxVal, fcRa, fcInfo, clen, flPc) then
				ops[flPc] = VOP.FORNLOOP_SLOW
			end
		end
	end

	local needsZero, lastFusedTail =
		computeNeedsZero(pcode, clen, proto.numparams, maxstack, hasOpenTop, jTargetsBuf), 0
	for fi = 1, nFuse do
		local fpc = fuseCands[fi]
		if fpc <= lastFusedTail then
			continue
		end
		local fop = ops[fpc]
		if fop == VOP.NAMECALL or fop == VOP.GETTABLEKS or fop == VOP.GETIMPORT then
			local callPc = fpc + 2
			if
				callPc <= clen
				and ops[callPc] == VOP.CALL
				and argA[callPc] == argA[fpc]
				and buffer.readu8(jTargetsBuf, callPc) == 0
			then
				ops[fpc], lastFusedTail =
					if fop == VOP.NAMECALL
						then VOP.NAMECALL_CALL
						elseif fop == VOP.GETTABLEKS then VOP.GETTABLEKS_CALL
						else VOP.GETIMPORT_CALL,
					callPc
			end
		else
			local nextPc = fpc + 1
			if nextPc <= clen and buffer.readu8(jTargetsBuf, nextPc) == 0 then
				local op2 = ops[nextPc]
				if
					fop == VOP.LOADN
					and op2 >= VOP.JUMPIFLT
					and op2 <= VOP.JUMPIFNOTLT
					and argC[nextPc] == argA[fpc]
					and argA[nextPc] ~= argA[fpc]
				then
					auxVal[fpc], argB[fpc], argA[fpc], argC[fpc], argD[fpc], ops[fpc], lastFusedTail =
						argD[fpc],
						argA[fpc],
						argA[nextPc],
						op2 - VOP.JUMPIFLT,
						argD[nextPc],
						VOP.LOADN_JUMPIFCMP,
						nextPc
				elseif fop == VOP.ADDK and (op2 == VOP.FORNLOOP or op2 == VOP.JUMPBACK) then
					argC[fpc], ops[fpc], argD[fpc], lastFusedTail =
						if op2 == VOP.FORNLOOP then argA[nextPc] else argC[fpc],
						if op2 == VOP.FORNLOOP then VOP.ADDK_FORNLOOP else VOP.ADDK_JUMPBACK,
						argD[nextPc],
						nextPc
				elseif fop == VOP.ADD and op2 == VOP.FORNLOOP then
					auxVal[fpc], argD[fpc], ops[fpc], lastFusedTail =
						argA[nextPc], argD[nextPc], VOP.ADD_FORNLOOP, nextPc
				elseif fop == VOP.MULK and (op2 == VOP.ADDK or op2 == VOP.SUBK) and argB[nextPc] == argA[fpc] then
					argC[fpc], argA[fpc], argD[fpc], ops[fpc], lastFusedTail =
						argA[fpc] * 2 + (if op2 == VOP.SUBK then 1 else 0),
						argA[nextPc],
						auxVal[nextPc] :: number,
						VOP.AFFINE_K,
						nextPc
				elseif
					fop == VOP.GETTABLE
					and (op2 == VOP.JUMPIFLT or op2 == VOP.JUMPIFLE or op2 == VOP.JUMPIFNOTLE or op2 == VOP.JUMPIFNOTLT)
					and argA[nextPc] == argA[fpc]
					and argC[nextPc] ~= argA[fpc]
				then
					local sub = if op2 <= VOP.JUMPIFLE then op2 - VOP.JUMPIFLT else op2 - VOP.JUMPIFNOTLE + 2
					argD[fpc], auxVal[fpc], ops[fpc], lastFusedTail =
						argD[nextPc], sub * 512 + argC[nextPc], VOP.GETTABLE_JUMPIFCMP, nextPc
				end
			end
		end
	end
	return {
		code = pcode,
		ops = ops,
		argA = argA,
		argB = argB,
		argC = argC,
		argD = argD,
		fcRa = fcRa,
		auxVal = auxVal,
		fcInfo = fcInfo,
		kTypes = kTypes,
		kValues = kValues,
		baseKVals = kv,
		importIndices = importIndices,
		hasOpenTop = hasOpenTop,
		needsZero = needsZero,
	},
		nil
end

local function verifyProtoBody(proto: Proto, protos: { Proto }, fromBinary: boolean?): string?
	local _, err = scanProto(proto, protos, fromBinary, true, false)
	return err
end
local function verifyModule(protoModule: ProtoModule, skipProtoCheck: boolean, fromBinary: boolean?): string?
	if not fromBinary then
		if not isPlainTable(protoModule) then
			return "invalid proto module"
		elseif protoModule.strings ~= nil and not isPlainTable(protoModule.strings) then
			return "invalid strings table"
		elseif protoModule.userdataTypes ~= nil and not isPlainTable(protoModule.userdataTypes) then
			return "invalid userdataTypes table"
		end
	end
	local modVer, protos, mainid = protoModule.version, protoModule.protos, protoModule.mainid
	if modVer == Tags.LBC_VERSION_CLASSES then
		return "unsupported experimental class bytecode (v100)"
	elseif not isIntRange(modVer, Tags.LBC_VERSION_MIN, Tags.LBC_VERSION_MAX) then
		return "unsupported bytecode version"
	elseif not fromBinary and (not isPlainTable(protos) or #protos == 0) then
		return "invalid protos table"
	elseif not isIntRange(mainid, 0, #protos - 1) or not protos[mainid + 1] then
		return "invalid main proto id"
	elseif skipProtoCheck then
		return nil
	end
	local nprotos = #protos
	if not fromBinary then
		for i = 1, nprotos do
			local p = protos[i]
			if
				not isPlainTable(p)
				or not isIntRange(p.id, 0, nprotos - 1)
				or protos[p.id + 1] ~= p
				or not isValidProtoHeader(p)
			then
				return "malformed proto header"
			end
		end
	end
	if protos[mainid + 1].nups ~= 0 then
		return "main proto cannot have upvalues"
	end
	local upvalState: UpvalWriteState = { written = {}, valCaps = {}, upvalEdges = {} }
	for i = 1, nprotos do
		local _, verifyErr = scanProto(protos[i], protos, fromBinary, true, false, upvalState)
		if verifyErr then
			return verifyErr
		end
	end
	local valCaps = upvalState.valCaps
	local nValCaps = #valCaps
	if nValCaps > 0 then
		local written, upvalEdges = upvalState.written, upvalState.upvalEdges
		local nEdges = #upvalEdges
		if nEdges > 0 then
			local changed = true
			while changed do
				changed = false
				for i = 1, nEdges, 4 do
					local pIdx, pSlot, cIdx, cSlot =
						upvalEdges[i], upvalEdges[i + 1], upvalEdges[i + 2], upvalEdges[i + 3]
					local cW = written[cIdx]
					if cW ~= nil and cW[cSlot] then
						local pW = written[pIdx]
						if pW == nil then
							pW = {}
							written[pIdx] = pW
						end
						if not pW[pSlot] then
							pW[pSlot] = true
							changed = true
						end
					end
				end
			end
		end
		for i = 1, nValCaps, 2 do
			local cW = written[valCaps[i]]
			if cW ~= nil and cW[valCaps[i + 1]] then
				return "cannot capture mutated upvalue by value"
			end
		end
	end
	return nil
end

local EMPTY_BOOL_ARR: { boolean } = table.freeze({}) :: { boolean }
local EMPTY_STR_ARR: { string } = table.freeze({}) :: { string }
local EMPTY_NUM_BOOL_MAP: { [number]: boolean } = table.freeze({}) :: { [number]: boolean }
local SINGLE_PROTO_MUT_MAP: { [number]: { boolean } } = table.freeze({ EMPTY_BOOL_ARR }) :: any
local DIRECT_ACC_SCRATCH: DirectInfoAcc = {
	usesIntrospection = false,
	usesCoroutine = false,
	usesSetmetatable = false,
	mutatesStdRoot = false,
	usesUnderscoreG = false,
	readsNonStdGlobal = false,
	usesMath = false,
	usedRootsSet = nil,
	usedStdRoots = nil,
	selfCapturedProtos = nil,
}
local UPVAL_STATE_SCRATCH: UpvalWriteState = {
	written = {},
	valCaps = {},
	upvalEdges = {},
	refCaps = {},
	setupvalWrites = {},
}

-- Single-pass upfront verification of all protos in a binary chunk, accumulating Direct VM
-- eligibility info and per-proto upvalue mutability in the same scan (zero second bytecode scan).
local function verifyBinaryForDirect(
	protos: { Proto },
	mainProto: Proto
): (DirectModuleInfo?, { [number]: { boolean } }?, string?)
	if mainProto.nups ~= 0 then
		return nil, nil, "main proto cannot have upvalues"
	end
	local nprotos = #protos
	local acc = DIRECT_ACC_SCRATCH
	acc.usesIntrospection = false
	acc.usesCoroutine = false
	acc.usesSetmetatable = false
	acc.mutatesStdRoot = false
	acc.usesUnderscoreG = false
	acc.readsNonStdGlobal = false
	acc.usesMath = false
	acc.usedRootsSet = nil
	acc.usedStdRoots = nil
	acc.selfCapturedProtos = nil
	if nprotos == 1 then
		local _, verifyErr = scanProto(mainProto, protos, true, true, false, nil, acc)
		local usedStdRoots = acc.usedStdRoots or EMPTY_STR_ARR
		local selfCapturedProtos = acc.selfCapturedProtos or EMPTY_NUM_BOOL_MAP
		acc.usedRootsSet, acc.usedStdRoots, acc.selfCapturedProtos = nil, nil, nil
		if verifyErr then
			return nil, nil, verifyErr
		end
		local info: DirectModuleInfo = {
			canUse = not acc.usesIntrospection,
			mutatesStdRoot = acc.mutatesStdRoot,
			usesUnderscoreG = acc.usesUnderscoreG,
			readsNonStdGlobal = acc.readsNonStdGlobal,
			usesMath = acc.usesMath,
			usedStdRoots = usedStdRoots,
			selfCapturedProtos = selfCapturedProtos,
		}
		return info, if mainProto.id == 0 then SINGLE_PROTO_MUT_MAP else { [mainProto.id + 1] = EMPTY_BOOL_ARR }, nil
	end
	local upvalState = UPVAL_STATE_SCRATCH
	local written, valCaps, upvalEdges = upvalState.written, upvalState.valCaps, upvalState.upvalEdges
	local refCaps, setupvalWrites = upvalState.refCaps :: { number }, upvalState.setupvalWrites :: { number }
	table.clear(written)
	table.clear(valCaps)
	table.clear(upvalEdges)
	table.clear(refCaps)
	table.clear(setupvalWrites)
	for i = 1, nprotos do
		local _, verifyErr = scanProto(protos[i], protos, true, true, false, upvalState, acc)
		if verifyErr then
			acc.usedRootsSet, acc.usedStdRoots, acc.selfCapturedProtos = nil, nil, nil
			return nil, nil, verifyErr
		end
	end
	local nValCaps, nEdges = #valCaps, #upvalEdges
	if nValCaps > 0 then
		if nEdges > 0 then
			local changed = true
			while changed do
				changed = false
				for i = 1, nEdges, 4 do
					local pIdx, pSlot, cIdx, cSlot =
						upvalEdges[i], upvalEdges[i + 1], upvalEdges[i + 2], upvalEdges[i + 3]
					local cW = written[cIdx]
					if cW ~= nil and cW[cSlot] then
						local pW = written[pIdx]
						if pW == nil then
							pW = {}
							written[pIdx] = pW
						end
						if not pW[pSlot] then
							pW[pSlot] = true
							changed = true
						end
					end
				end
			end
		end
		for i = 1, nValCaps, 2 do
			local cW = written[valCaps[i]]
			if cW ~= nil and cW[valCaps[i + 1]] then
				acc.usedRootsSet, acc.usedStdRoots, acc.selfCapturedProtos = nil, nil, nil
				return nil, nil, "cannot capture mutated upvalue by value"
			end
		end
	end
	local mutMap: { [number]: { boolean } } = table.create(nprotos) :: any
	for i = 1, nprotos do
		local p = protos[i]
		mutMap[p.id + 1] = if p.nups == 0 then EMPTY_BOOL_ARR else table.create(p.nups, false)
	end
	for i = 1, #setupvalWrites, 2 do
		mutMap[setupvalWrites[i]][setupvalWrites[i + 1]] = true
	end
	for i = 1, #refCaps, 2 do
		mutMap[refCaps[i]][refCaps[i + 1]] = true
	end
	if nEdges > 0 then
		local changed = true
		while changed do
			changed = false
			for i = 1, nEdges, 4 do
				local pIdx, pSlot, cIdx, cSlot = upvalEdges[i], upvalEdges[i + 1], upvalEdges[i + 2], upvalEdges[i + 3]
				if mutMap[pIdx][pSlot + 1] and not mutMap[cIdx][cSlot + 1] then
					mutMap[cIdx][cSlot + 1] = true
					changed = true
				end
			end
		end
	end
	local usedStdRoots = acc.usedStdRoots or EMPTY_STR_ARR
	local selfCapturedProtos = acc.selfCapturedProtos or EMPTY_NUM_BOOL_MAP
	acc.usedRootsSet, acc.usedStdRoots, acc.selfCapturedProtos = nil, nil, nil
	local info: DirectModuleInfo = {
		canUse = not acc.usesIntrospection,
		mutatesStdRoot = acc.mutatesStdRoot,
		usesUnderscoreG = acc.usesUnderscoreG,
		readsNonStdGlobal = acc.readsNonStdGlobal,
		usesMath = acc.usesMath,
		usedStdRoots = usedStdRoots,
		selfCapturedProtos = selfCapturedProtos,
	}
	return info, mutMap, nil
end

local EMPTY_FROZEN: any = table.freeze({})
@native
local function instantiatePredecoded(
	tmpl: ProtoTemplate,
	proto: Proto,
	env: { [any]: any },
	safeRootsMask: number
): PredecodedProto
	local importIndices, kv = tmpl.importIndices, tmpl.baseKVals
	if importIndices then
		kv = table.clone(kv)
		if safeRootsMask ~= 0 then
			for _, ki in importIndices do
				kv[ki] = RuntimeEnv.resolveImportConstant(proto, env, tmpl.kValues[ki], safeRootsMask)
			end
		end
	end
	local fcRa = tmpl.fcRa
	if fcRa ~= nil then
		if safeRootsMask == ALL_SAFE_ROOTS then
			fcRa = table.clone(fcRa)
		elseif safeRootsMask == 0 then
			fcRa = nil
		else
			local fcInfo, filtered: { [number]: number }? = tmpl.fcInfo, nil
			for pcKey, raVal in fcRa do
				local fc = if fcInfo then fcInfo[pcKey] else nil
				if fc and fc.rootBit ~= 0 and bit32.band(safeRootsMask, fc.rootBit) == fc.rootBit then
					filtered = filtered or {}
					(filtered :: { [number]: number })[pcKey] = raVal
				end
			end
			fcRa = filtered
		end
	end
	local out: any = table.clone(tmpl)
	out.fcRa, out.fcInfo, out.kVals, out.importIndices =
		fcRa or EMPTY_FROZEN, tmpl.fcInfo or EMPTY_FROZEN, kv, importIndices or EMPTY_FROZEN
	return out :: PredecodedProto
end

local function verify(input: string | buffer | ProtoModule, decoder: Types.BytecodeDecoder?): (boolean, string?)
	if
		decoder ~= nil
		and type(decoder) ~= "function"
		and not (type(decoder) == "table" and type((decoder :: any).decode) == "function")
	then
		CallerError.throw("invalid bytecode decoder", 2)
	end
	local t, protoMod: ProtoModule?, fromBin = type(input), nil, false
	if t == "string" or t == "buffer" then
		local pm, deserErr = BytecodeCodec.deserialize(input :: string | buffer, decoder)
		if not pm then
			return false, deserErr or "invalid bytecode"
		end
		protoMod, fromBin = pm, decoder == nil
	elseif t == "table" then
		if decoder ~= nil then
			CallerError.throw("decoder cannot be used with a ProtoModule", 2)
		end
		protoMod = input :: ProtoModule
	else
		CallerError.throw("bad argument #1 to 'verify' (string, buffer, or ProtoModule expected, got " .. t .. ")", 2)
	end
	local verifyErr = verifyModule(protoMod :: ProtoModule, false, fromBin)
	return verifyErr == nil, verifyErr
end

return table.freeze({
	verify = verify,
	verifyProtoBody = verifyProtoBody,
	verifyModule = verifyModule,
	verifyBinaryForDirect = verifyBinaryForDirect,
	verifyAndPredecodeProto = function(
		proto: Proto,
		protos: { Proto },
		fromBinary: boolean?
	): (ProtoTemplate?, string?)
		return scanProto(proto, protos, fromBinary, true, true)
	end,
	cloneDuptableSeed = cloneDuptableSeed,
	predecodeProtoTemplate = function(proto: Proto): ProtoTemplate
		return (scanProto(proto, nil, true, false, true)) :: ProtoTemplate
	end,
	instantiatePredecoded = instantiatePredecoded,
	resolveDirectConstants = resolveDirectConstants,
	isSafeFornLoopRaw = isSafeFornLoopRaw,
	resolveFastcallDesc = resolveFastcallDesc,
	computeNeedsZeroForDirect = computeNeedsZeroForDirect,
})
