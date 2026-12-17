--!strict
--!optimize 2
-- Fastcall builtin dispatch table and fast ipairs iterator for the Luau VM.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeDefs = require("../../Internal/BytecodeDefs")
local RuntimeEnv = require("./RuntimeEnv")

local wrapExtractedValue, getActiveRlWrappers = RuntimeEnv.wrapExtractedValue, RuntimeEnv.getActiveRlWrappers
local invalidateEnvRoot, invalidateEnvAll = RuntimeEnv.invalidateEnvRoot, RuntimeEnv.invalidateEnvAll
local envContexts, cleanVmEnvs, markEnvNeedsHostWrappers, recordLockedMetatable =
	RuntimeEnv.envContexts,
	RuntimeEnv.cleanVmEnvs,
	RuntimeEnv.markEnvNeedsHostWrappers,
	RuntimeEnv.recordLockedMetatable
local Builtins: { [string]: number } = BytecodeDefs.Builtins :: any
local VOP = RuntimeEnv.VOP
local VOP_FASTCALL1, VOP_FASTCALL2, VOP_FASTCALL2K, VOP_FASTCALL3, VOP_FASTCALL =
	VOP.FASTCALL1, VOP.FASTCALL2, VOP.FASTCALL2K, VOP.FASTCALL3, VOP.FASTCALL
local typeofFn: (any) -> string = (typeof or type) :: any
local hostInext: any = (ipairs :: any)({})

export type FastcallHandler = (
	frame: any,
	arg1: any,
	arg2: any,
	arg3: any,
	nargs: number,
	callNresults: number,
	ra: number
) -> (number, any, any)

export type FastcallDesc = {
	bfid: number,
	ra: number,
	callB: number,
	callNresults: number,
	callPc: number,
	afterCallPc: number,
	handler: FastcallHandler?,
	rootBit: number,
}

local function inext(tbl: { [any]: any }, idx: number?): (number?, any)
	local nextIdx = (idx or 0) + 1
	local v = rawget(tbl, nextIdx)
	if v ~= nil then
		if type(v) == "function" or type(v) == "table" then
			v = wrapExtractedValue(v, getActiveRlWrappers())
		end
		return nextIdx, v
	end
	return nil, nil
end

local function isByte(v: any): boolean
	return type(v) == "number" and v >= 0 and v <= 255
end

local mathExt: { [string]: any } = (math :: unknown) :: { [string]: any }
local vecLib: any = if vector then vector else nil
local vecCreate: ((number, number, number, number?) -> any)? = if vecLib then vecLib.create else nil
local hasBufferLib: boolean = buffer ~= nil
local hostVectorSize = 0
if vecCreate then
	local okW, wVal = pcall(function()
		return (vecCreate(0, 0, 0, 1) :: any).w
	end)
	hostVectorSize = if okW and wVal == 1 then 4 else 3
end

local function makeUnary(kind: string, fn: (any) -> any): FastcallHandler
	@native
	local function handler(_f: any, a1: any, _a2: any, _a3: any, n: number): (number, any, any)
		return if n >= 1 and type(a1) == kind then 1 else -1, if n >= 1 and type(a1) == kind then fn(a1) else nil, nil
	end
	return handler
end
local function makeBinary(kind: string, fn: (any, any) -> any, exact2: boolean?): FastcallHandler
	@native
	local function handler(_f: any, a1: any, a2: any, _a3: any, n: number): (number, any, any)
		if (if exact2 then n == 2 else n >= 2) and type(a1) == kind and type(a2) == kind then
			return 1, fn(a1, a2), nil
		end
		return -1, nil, nil
	end
	return handler
end
local function makeTriNum(fn: (...number) -> any): FastcallHandler
	@native
	local function handler(_f: any, a1: any, a2: any, a3: any, n: number): (number, any, any)
		if n == 2 and type(a1) == "number" and type(a2) == "number" then
			return 1, fn(a1, a2), nil
		elseif n == 3 and type(a1) == "number" and type(a2) == "number" and type(a3) == "number" then
			return 1, fn(a1, a2, a3), nil
		end
		return -1, nil, nil
	end
	return handler
end
local function makeAny1(fn: (any) -> any, exact1: boolean?): FastcallHandler
	@native
	local function handler(_f: any, a1: any, _a2: any, _a3: any, n: number): (number, any, any)
		local ok = if exact1 then n == 1 else n >= 1
		return if ok then 1 else -1, if ok then fn(a1) else nil, nil
	end
	return handler
end
local function makeBufRW(isWrite: boolean, fn: any, width: number): FastcallHandler
	@native
	local function handler(_f: any, a1: any, a2: any, a3: any, n: number): (number, any, any)
		if
			n >= (if isWrite then 3 else 2)
			and type(a1) == "buffer"
			and type(a2) == "number"
			and a2 >= 0
			and (not isWrite or type(a3) == "number")
			and a2 + width <= buffer.len(a1)
		then
			if isWrite then
				fn(a1, a2, a3)
				return 0, nil, nil
			end
			return 1, fn(a1, a2), nil
		end
		return -1, nil, nil
	end
	return handler
end
local function makeBufVec(isWrite: boolean, lanes: number): FastcallHandler
	@native
	local function handler(_f: any, a1: any, a2: any, a3: any, n: number): (number, any, any)
		if
			hasBufferLib
			and vecCreate
			and lanes <= hostVectorSize
			and n >= (if isWrite then 3 else 2)
			and type(a1) == "buffer"
			and type(a2) == "number"
			and a2 == a2
			and a2 > -1
			and a2 < 2147483648
			and (not isWrite or type(a3) == "vector")
		then
			local off = if a2 >= 0 then math.floor(a2) else 0
			if off + lanes * 4 <= buffer.len(a1) then
				if isWrite then
					local v = a3 :: any
					buffer.writef32(a1, off, v.x)
					buffer.writef32(a1, off + 4, v.y)
					if lanes >= 3 then
						buffer.writef32(a1, off + 8, v.z)
					end
					if lanes >= 4 then
						buffer.writef32(a1, off + 12, v.w)
					end
					return 0, nil, nil
				end
				local x, y = buffer.readf32(a1, off), buffer.readf32(a1, off + 4)
				local z, w =
					if lanes >= 3 then buffer.readf32(a1, off + 8) else 0,
					if lanes >= 4 then buffer.readf32(a1, off + 12) else 0
				return 1, (if hostVectorSize == 4 then vecCreate(x, y, z, w) else vecCreate(x, y, z)), nil
			end
		end
		return -1, nil, nil
	end
	return handler
end

local FASTCALL_HANDLERS: { [number]: FastcallHandler } = table.create(140) :: { [number]: FastcallHandler }
local PURE_UNARY_NUM_FNS: { [number]: (number) -> any } = {}
local PURE_BINARY_NUM_FNS: { [number]: (number, number) -> any } = {}
local function regLib(
	prefix: string,
	lib: { [string]: any },
	words: string,
	wrap: (any) -> FastcallHandler,
	pureDst: { [number]: any }?
)
	for name in string.gmatch(words, "%S+") do
		local fn = lib[string.lower(name)]
		if fn ~= nil then
			local id = Builtins[prefix .. name]
			FASTCALL_HANDLERS[id] = wrap(fn)
			if pureDst ~= nil then
				pureDst[id] = fn
			end
		end
	end
end
local function makeKindWrap(kind: string, isBin: boolean?, exact2: boolean?): (any) -> FastcallHandler
	return function(fn: any): FastcallHandler
		return if isBin then makeBinary(kind, fn, exact2) else makeUnary(kind, fn)
	end
end
local num1, num2 = makeKindWrap("number"), makeKindWrap("number", true)
regLib(
	"LBF_MATH_",
	mathExt,
	"ABS ACOS ASIN ATAN CEIL COS COSH DEG EXP FLOOR LOG10 RAD ROUND SIGN SIN SINH SQRT TAN TANH",
	num1,
	PURE_UNARY_NUM_FNS
)
regLib("LBF_MATH_", mathExt, "ISNAN ISINF ISFINITE", num1)
regLib("LBF_BIT32_", bit32 :: any, "BNOT COUNTLZ COUNTRZ BYTESWAP", num1, PURE_UNARY_NUM_FNS)
regLib("LBF_MATH_", mathExt, "ATAN2 FMOD POW LDEXP", num2, PURE_BINARY_NUM_FNS)
regLib("LBF_BIT32_", bit32 :: any, "LSHIFT RSHIFT ARSHIFT LROTATE RROTATE", num2, PURE_BINARY_NUM_FNS)
regLib("LBF_MATH_", mathExt, "MIN MAX", makeTriNum, PURE_BINARY_NUM_FNS)
regLib("LBF_BIT32_", bit32 :: any, "BAND BXOR BOR", makeTriNum, PURE_BINARY_NUM_FNS)
regLib("LBF_BIT32_", bit32 :: any, "BTEST", makeTriNum)

if vecLib then
	regLib("LBF_VECTOR_", vecLib, "MAGNITUDE NORMALIZE FLOOR CEIL ABS SIGN", makeKindWrap("vector"))
	regLib("LBF_VECTOR_", vecLib, "CROSS DOT", makeKindWrap("vector", true, false))
	regLib("LBF_VECTOR_", vecLib, "MIN MAX", makeKindWrap("vector", true, true))
end

if hasBufferLib then
	local bufLib: { [string]: any } = buffer :: any
	for name, w in
		string.gmatch(
			"READI8:1 READU8:1 READI16:2 READU16:2 READI32:4 READU32:4 READF32:4 READF64:8 WRITEU8:1 WRITEU16:2 WRITEU32:4 WRITEF32:4 WRITEF64:8",
			"(%u+%w+):(%d)"
		)
	do
		FASTCALL_HANDLERS[Builtins["LBF_BUFFER_" .. name]] =
			makeBufRW(string.sub(name, 1, 1) == "W", bufLib[string.lower(name)], tonumber(w) :: number)
	end
end
for lanes = 2, 4 do
	FASTCALL_HANDLERS[Builtins["LBF_BUFFER_READVECTORF32X" .. lanes]] = makeBufVec(false, lanes)
	FASTCALL_HANDLERS[Builtins["LBF_BUFFER_WRITEVECTORF32X" .. lanes]] = makeBufVec(true, lanes)
end

local function makeNum3(fn: any, chkBounds: boolean?): FastcallHandler
	@native
	local function handler(_f: any, a1: any, a2: any, a3: any, n: number): (number, any, any)
		if
			n >= 3
			and type(a1) == "number"
			and type(a2) == "number"
			and type(a3) == "number"
			and (not chkBounds or a2 <= a3)
		then
			return 1, fn(a1, a2, a3), nil
		end
		return -1, nil, nil
	end
	return handler
end

@native
local function invalidateIfEnv(tstate: any, tbl: any, key: any?)
	local meta = tstate.fMeta[tstate.depth]
	local ctx = meta.ctx
	if tbl == meta.env or tbl == ctx.env or envContexts[tbl] ~= nil then
		local c = if tbl == meta.env or tbl == ctx.env then ctx else nil
		if key ~= nil then
			invalidateEnvRoot(c, tbl, key)
		else
			invalidateEnvAll(c, tbl)
		end
	end
end
@native
local function markEnvWriteIfTracked(tstate: any, tbl: any, val: any)
	local vt = type(val)
	if vt == "table" or vt == "function" or vt == "userdata" then
		local meta = tstate.fMeta[tstate.depth]
		local ctx = meta.ctx
		if tbl == meta.env or tbl == ctx.env or envContexts[tbl] ~= nil or cleanVmEnvs[tbl] then
			cleanVmEnvs[tbl] = nil
			markEnvNeedsHostWrappers(tbl)
		end
	end
end

FASTCALL_HANDLERS[Builtins.LBF_ASSERT] = function(_f, a1, a2, _a3, n): (number, any, any)
	return if a1 and (n == 1 or n == 2) then n else -1, a1, if n == 2 then a2 else nil
end
FASTCALL_HANDLERS[Builtins.LBF_MATH_LOG] = function(_f, a1, a2, _a3, n): (number, any, any)
	if type(a1) == "number" and (n == 1 or (n >= 2 and type(a2) == "number")) then
		return 1, (if n == 1 then math.log(a1) else math.log(a1, a2)), nil
	end
	return -1, nil, nil
end
FASTCALL_HANDLERS[Builtins.LBF_MATH_CLAMP] = makeNum3(math.clamp, true)
for name in string.gmatch("FREXP MODF", "%S+") do
	local fn = mathExt[string.lower(name)]
	FASTCALL_HANDLERS[Builtins["LBF_MATH_" .. name]] = function(_f, a1, _a2, _a3, n): (number, any, any)
		if n >= 1 and type(a1) == "number" then
			local r1, r2 = fn(a1)
			return 2, r1, r2
		end
		return -1, nil, nil
	end
end
if mathExt.lerp ~= nil then
	FASTCALL_HANDLERS[Builtins.LBF_MATH_LERP] = makeNum3(mathExt.lerp)
end
FASTCALL_HANDLERS[Builtins.LBF_BIT32_EXTRACT] = function(_f, a1, a2, a3, n): (number, any, any)
	if type(a1) == "number" and type(a2) == "number" then
		local f, w = math.floor(a2), if n == 3 and type(a3) == "number" then math.floor(a3) else 1
		if (n == 2 or (n == 3 and type(a3) == "number")) and f >= 0 and w > 0 and f + w <= 32 then
			return 1, bit32.extract(a1, f, w), nil
		end
	end
	return -1, nil, nil
end
FASTCALL_HANDLERS[Builtins.LBF_BIT32_EXTRACTK] = function(_f, a1, a2, _a3, n): (number, any, any)
	if n >= 2 and type(a1) == "number" and type(a2) == "number" and a2 == a2 then
		local fw = math.floor(a2)
		local f, w = bit32.band(fw, 31), bit32.rshift(fw, 5) + 1
		if fw >= 0 and fw < 1024 and f + w <= 32 then
			return 1, bit32.extract(a1, f, w), nil
		end
	end
	return -1, nil, nil
end
FASTCALL_HANDLERS[Builtins.LBF_BIT32_REPLACE] = function(_f, a1, a2, a3, n): (number, any, any)
	if n == 3 and type(a1) == "number" and type(a2) == "number" and type(a3) == "number" then
		local f = math.floor(a3)
		if f >= 0 and f < 32 then
			return 1, bit32.replace(a1, a2, f), nil
		end
	end
	return -1, nil, nil
end

FASTCALL_HANDLERS[Builtins.LBF_TYPE] = makeAny1(type)
FASTCALL_HANDLERS[Builtins.LBF_TYPEOF] = makeAny1(typeofFn)
FASTCALL_HANDLERS[Builtins.LBF_TONUMBER] = makeAny1(tonumber, true)
FASTCALL_HANDLERS[Builtins.LBF_TOSTRING] = makeAny1(tostring)
FASTCALL_HANDLERS[Builtins.LBF_STRING_LEN] = makeUnary("string", function(s)
	return #(s :: string)
end)
@native
local function fcStringByte(_f: any, a1: any, a2: any, _a3: any, n: number): (number, any, any)
	local res = if type(a1) ~= "string"
		then nil
		elseif n == 1 then string.byte(a1)
		elseif n == 2 and type(a2) == "number" then string.byte(a1, a2)
		else nil
	return if res ~= nil then 1 else -1, res, nil
end
@native
local function fcStringChar(_f: any, a1: any, a2: any, a3: any, n: number): (number, any, any)
	if n == 1 and isByte(a1) then
		return 1, string.char(a1), nil
	elseif n == 2 and isByte(a1) and isByte(a2) then
		return 1, string.char(a1, a2), nil
	elseif n == 3 and isByte(a1) and isByte(a2) and isByte(a3) then
		return 1, string.char(a1, a2, a3), nil
	end
	return -1, nil, nil
end
@native
local function fcStringSub(_f: any, a1: any, a2: any, a3: any, n: number): (number, any, any)
	if type(a1) == "string" and type(a2) == "number" and (n == 2 or (n >= 3 and type(a3) == "number")) then
		return 1, (if n == 2 then string.sub(a1, a2) else string.sub(a1, a2, a3)), nil
	end
	return -1, nil, nil
end
@native
local function fcTableInsert(tstate: any, a1: any, a2: any, _a3: any, n: number): (number, any, any)
	local ctx = tstate.fMeta[tstate.depth].ctx
	if
		ctx.maxTableSize == nil
		and ctx.maxMemoryBytes == nil
		and n == 2
		and type(a1) == "table"
		and not table.isfrozen(a1)
		and getmetatable(a1 :: any) == nil
	then
		markEnvWriteIfTracked(tstate, a1, a2)
		table.insert(a1, a2)
		return 0, nil, nil
	end
	return -1, nil, nil
end
@native
local function fcTableUnpack(
	tstate: any,
	a1: any,
	a2: any,
	a3: any,
	n: number,
	callNresults: number,
	ra: number
): (number, any, any)
	if callNresults < 0 and n >= 1 and type(a1) == "table" and getmetatable(a1 :: any) == nil then
		local tbl: { any } = a1 :: any
		local cnt = if n == 1
			then rawlen(tbl)
			elseif n == 3 and a2 == 1 and type(a3) == "number" then (if a3 >= 0
				then math.floor(a3)
				else math.ceil(a3))
			else -1
		if cnt >= 0 and cnt <= 255 and cnt <= rawlen(tbl) then
			local d = tstate.depth
			local stack, ctx = tstate.fStack[d], tstate.fMeta[d].ctx
			local wr, needWrap = ctx.resourceLimitWrappers, ctx.needsHostWrappers
			for i = 1, cnt do
				local v = rawget(tbl, i)
				stack[ra + i - 1] = if needWrap
						and v ~= nil
						and (type(v) == "function" or type(v) == "table")
					then wrapExtractedValue(v, wr)
					else v
			end
			tstate.fTop[d] = ra + cnt
			return -2, nil, nil
		end
	end
	return -1, nil, nil
end
@native
local function fcTableCreate(tstate: any, a1: any, a2: any, _a3: any, n: number): (number, any, any)
	local ctx = tstate.fMeta[tstate.depth].ctx
	if ctx.maxMemoryBytes == nil and n >= 1 and type(a1) == "number" and a1 == a1 and a1 > -1 and a1 <= 65536 then
		local size = if a1 >= 0 then math.floor(a1) else 0
		if ctx.maxTableSize == nil or size <= ctx.maxTableSize then
			return 1, (if n >= 2 then table.create(size, a2) else table.create(size)), nil
		end
	end
	return -1, nil, nil
end
@native
local function fcTableClear(tstate: any, a1: any, _a2: any, _a3: any, n: number): (number, any, any)
	if n >= 1 and type(a1) == "table" and not table.isfrozen(a1 :: any) then
		invalidateIfEnv(tstate, a1, nil)
		table.clear(a1 :: any)
		return 0, nil, nil
	end
	return -1, nil, nil
end
@native
local function fcRawget(tstate: any, a1: any, a2: any, _a3: any, n: number): (number, any, any)
	if n >= 2 and type(a1) == "table" and RuntimeEnv.roProxyData[a1] == nil then
		local res = rawget(a1 :: any, a2)
		if res ~= nil and (type(res) == "function" or type(res) == "table") then
			res = wrapExtractedValue(res, tstate.fMeta[tstate.depth].ctx.resourceLimitWrappers)
		end
		return 1, res, nil
	end
	return -1, nil, nil
end
@native
local function fcRawset(tstate: any, a1: any, a2: any, a3: any, n: number): (number, any, any)
	local ctx = tstate.fMeta[tstate.depth].ctx
	if
		ctx.maxMemoryBytes == nil
		and ctx.maxTableSize == nil
		and n >= 3
		and type(a1) == "table"
		and not table.isfrozen(a1 :: any)
		and a2 ~= nil
		and not (type(a2) == "number" and a2 ~= a2)
	then
		invalidateIfEnv(tstate, a1, a2)
		markEnvWriteIfTracked(tstate, a1, a3)
		return 1, rawset(a1 :: any, a2, a3), nil
	end
	return -1, nil, nil
end
@native
local function fcRawequal(_f: any, a1: any, a2: any, _a3: any, n: number): (number, any, any)
	return if n >= 2 then 1 else -1, if n >= 2 then rawequal(a1, a2) else nil, nil
end
@native
local function fcRawlen(_f: any, a1: any, _a2: any, _a3: any, n: number): (number, any, any)
	if n >= 1 and (type(a1) == "table" or type(a1) == "string") then
		return 1, rawlen(a1 :: any), nil
	end
	return -1, nil, nil
end
@native
local function fcSelectVararg(
	tstate: any,
	a1: any,
	_a2: any,
	_a3: any,
	n: number,
	callNresults: number
): (number, any, any)
	if n ~= -1 or callNresults ~= 1 then
		return -1, nil, nil
	end
	local d = tstate.depth
	local nvarargs = tstate.fNvarargs[d]
	if a1 == "#" or (type(a1) == "string" and string.byte(a1, 1) == 35) then
		return 1, nvarargs, nil
	elseif type(a1) == "number" then
		local idx = if a1 >= 0 then math.floor(a1) else math.ceil(a1)
		if idx >= 1 and idx <= nvarargs then
			return 1, tstate.fVarargs[d][idx], nil
		end
	end
	return -1, nil, nil
end
@native
local function fcGetmetatable(tstate: any, a1: any, _a2: any, _a3: any, n: number): (number, any, any)
	if n >= 1 then
		local res = if type(a1) == "string" then "The metatable is locked" else getmetatable(a1 :: any)
		if res ~= nil and (type(res) == "function" or type(res) == "table") then
			res = wrapExtractedValue(res, tstate.fMeta[tstate.depth].ctx.resourceLimitWrappers)
		end
		return 1, res, nil
	end
	return -1, nil, nil
end
@native
local function fcSetmetatable(tstate: any, a1: any, a2: any, _a3: any, n: number): (number, any, any)
	if
		n >= 2
		and type(a1) == "table"
		and not table.isfrozen(a1)
		and (a2 == nil or type(a2) == "table")
		and getmetatable(a1 :: any) == nil
	then
		invalidateIfEnv(tstate, a1, nil)
		local res = setmetatable(a1 :: any, a2 :: any)
		if a2 ~= nil then
			recordLockedMetatable(a1, a2)
		end
		return 1, res, nil
	end
	return -1, nil, nil
end
FASTCALL_HANDLERS[Builtins.LBF_STRING_BYTE] = fcStringByte
FASTCALL_HANDLERS[Builtins.LBF_STRING_CHAR] = fcStringChar
FASTCALL_HANDLERS[Builtins.LBF_STRING_SUB] = fcStringSub
FASTCALL_HANDLERS[Builtins.LBF_TABLE_INSERT] = fcTableInsert
FASTCALL_HANDLERS[Builtins.LBF_TABLE_UNPACK] = fcTableUnpack
FASTCALL_HANDLERS[Builtins.LBF_TABLE_CREATE] = fcTableCreate
FASTCALL_HANDLERS[Builtins.LBF_TABLE_CLEAR] = fcTableClear
FASTCALL_HANDLERS[Builtins.LBF_RAWGET] = fcRawget
FASTCALL_HANDLERS[Builtins.LBF_RAWSET] = fcRawset
FASTCALL_HANDLERS[Builtins.LBF_RAWEQUAL] = fcRawequal
FASTCALL_HANDLERS[Builtins.LBF_RAWLEN] = fcRawlen
FASTCALL_HANDLERS[Builtins.LBF_SELECT_VARARG] = fcSelectVararg
FASTCALL_HANDLERS[Builtins.LBF_GETMETATABLE] = fcGetmetatable
FASTCALL_HANDLERS[Builtins.LBF_SETMETATABLE] = fcSetmetatable
if vecCreate then
	FASTCALL_HANDLERS[Builtins.LBF_VECTOR] = function(_f, a1, a2, a3, n): (number, any, any)
		return if n == 3 and type(a1) == "number" and type(a2) == "number" and type(a3) == "number" then 1 else -1,
			if n == 3
					and type(a1) == "number"
					and type(a2) == "number"
					and type(a3) == "number"
				then vecCreate(a1, a2, a3)
				else nil,
			nil
	end
end
if vecLib then
	FASTCALL_HANDLERS[Builtins.LBF_VECTOR_CLAMP] = function(_f, a1, a2, a3, n): (number, any, any)
		if n >= 3 and type(a1) == "vector" and type(a2) == "vector" and type(a3) == "vector" then
			return 1, vecLib.clamp(a1, a2, a3), nil
		end
		return -1, nil, nil
	end
	if vecLib.lerp ~= nil then
		local vecLerp: (any, any, number) -> any = vecLib.lerp
		FASTCALL_HANDLERS[Builtins.LBF_VECTOR_LERP] = function(_f, a1, a2, a3, n): (number, any, any)
			if n >= 3 and type(a1) == "vector" and type(a2) == "vector" and type(a3) == "number" then
				return 1, vecLerp(a1, a2, a3), nil
			end
			return -1, nil, nil
		end
	end
end

@native
local function execFastcallOp(tstate: any, pc: number, op: number): number
	local step = if op == VOP_FASTCALL1 or op == VOP_FASTCALL then 1 else 2
	local d = tstate.depth
	local meta = tstate.fMeta[d]
	local mask = meta.ctx.safeRootsMask
	if mask == 0 then
		return pc + step
	end
	local pdata = meta.pdata
	local fcInfo = pdata.fcInfo
	local fc: FastcallDesc? = if fcInfo then fcInfo[pc] else nil
	if not fc or fc.rootBit == 0 or bit32.band(mask, fc.rootBit) ~= fc.rootBit or not fc.handler then
		return pc + step
	end
	local stack, ra, callB, callNresults = tstate.fStack[d], fc.ra, fc.callB, fc.callNresults
	local nargs: number, arg1: any, arg2: any, arg3: any
	if op == VOP_FASTCALL1 then
		if callB ~= 0 and callB ~= 2 then
			return pc + step
		end
		nargs, arg1 = if callB == 0 then -1 else 1, stack[pdata.argB[pc]]
	elseif op == VOP_FASTCALL2 or op == VOP_FASTCALL2K then
		if not (callB == 3 or (op == VOP_FASTCALL2K and callB == 4 and fc.bfid == Builtins.LBF_BIT32_EXTRACTK)) then
			return pc + step
		end
		nargs, arg1 = 2, stack[pdata.argB[pc]]
		arg2 = if op == VOP_FASTCALL2 then stack[pdata.argC[pc]] else pdata.auxVal[pc]
	elseif op == VOP_FASTCALL3 then
		if callB ~= 4 then
			return pc + step
		end
		nargs, arg1, arg2, arg3 = 3, stack[pdata.argB[pc]], stack[pdata.argC[pc]], stack[pdata.argB[pc + 1]]
	else
		if callB == 0 then
			return pc + step
		end
		nargs, arg1, arg2, arg3 = callB - 1, stack[ra + 1], stack[ra + 2], stack[ra + 3]
	end
	local resKind, res1, res2 = (fc.handler :: FastcallHandler)(tstate, arg1, arg2, arg3, nargs, callNresults, ra)
	if resKind == -1 then
		return pc + step
	elseif resKind == -2 then
		return fc.afterCallPc
	end
	if callNresults < 0 then
		if resKind >= 1 then
			stack[ra] = res1
		end
		if resKind == 2 then
			stack[ra + 1] = res2
		end
		tstate.fTop[d] = ra + resKind
	else
		if resKind >= 1 and callNresults >= 1 then
			stack[ra] = res1
		end
		if resKind == 2 and callNresults >= 2 then
			stack[ra + 1] = res2
		end
		for i = resKind, callNresults - 1 do
			stack[ra + i] = nil
		end
	end
	return fc.afterCallPc
end

local _, sample = pcall(function()
	error("@", 1)
end)

return table.freeze({
	FASTCALL_HANDLERS = FASTCALL_HANDLERS,
	PURE_UNARY_NUM_FNS = table.freeze(PURE_UNARY_NUM_FNS),
	PURE_BINARY_NUM_FNS = table.freeze(PURE_BINARY_NUM_FNS),
	execFastcallOp = execFastcallOp,
	hostInext = hostInext,
	inext = inext,
	chunkPrefix = string.match(tostring(sample), "^(.*):%d+: @$") or "",
})
