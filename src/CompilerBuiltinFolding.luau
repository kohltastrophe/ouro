--!strict
--!optimize 2
--!native
-- Luau 0.749 BuiltinFolding port (compile-time constant folding for builtin functions and math constants).
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local BytecodeDefs = require("./BytecodeDefs")
local CompilerBuiltins = require("./CompilerBuiltins")

local Builtins = BytecodeDefs.Builtins
local B = Builtins :: { [string]: number }
local CT, roundf = CompilerBuiltins.ConstantType, CompilerBuiltins.roundf
local f32Buf, charScratch: { number } = buffer.create(16), table.create(128) :: { number }
local function isInt32(v: number): boolean
	return v == v and v >= -2147483648.0 and v <= 2147483647.0
end
local function bit32U(v: number): number
	if v > -9223372036854775808.0 and v < 9223372036854775808.0 then
		return ((if v < 0 then math.ceil(v) else math.floor(v)) % 0x100000000) + 0
	end
	return 0
end
local function bit32S(v: number): number
	return if isInt32(v) then (if v < 0 then math.ceil(v) else math.floor(v)) else -2147483648
end
local UNARY_NUM: { [number]: (number) -> number } = {
	[Builtins.LBF_MATH_SIGN] = function(v: number): number
		return if v > 0.0 then 1.0 elseif v < 0.0 then -1.0 else 0.0
	end,
	[Builtins.LBF_BIT32_BNOT] = function(v: number): number
		return bit32.bnot(bit32U(v))
	end,
}
local S_UNARY = "abs acos asin atan ceil cosh cos deg exp floor log10 rad sinh sin sqrt tanh tan round"
for name in string.gmatch(S_UNARY, "%S+") do
	UNARY_NUM[B["LBF_MATH_" .. string.upper(name)]] = (math :: any)[name]
end
table.freeze(UNARY_NUM)
local UNARY_BOOL: { [number]: (number) -> boolean } = table.freeze({
	[Builtins.LBF_MATH_ISNAN] = function(x: number): boolean
		return x ~= x
	end,
	[Builtins.LBF_MATH_ISINF] = function(x: number): boolean
		return math.abs(x) == math.huge
	end,
	[Builtins.LBF_MATH_ISFINITE] = function(x: number): boolean
		return x == x and math.abs(x) ~= math.huge
	end,
})
local BINARY_NUM: { [number]: (number, number) -> number } = table.freeze({
	[Builtins.LBF_MATH_ATAN2] = math.atan2,
	[Builtins.LBF_MATH_FMOD] = math.fmod,
	[Builtins.LBF_MATH_POW] = function(a: number, b: number): number
		return a ^ b
	end,
})
local BIT32_SHIFT: { [number]: (number, number) -> number } = table.freeze({
	[Builtins.LBF_BIT32_ARSHIFT] = bit32.arshift,
	[Builtins.LBF_BIT32_LSHIFT] = bit32.lshift,
	[Builtins.LBF_BIT32_RSHIFT] = bit32.rshift,
})
local BIT32_ROT: { [number]: (number, number) -> number } = table.freeze({
	[Builtins.LBF_BIT32_LROTATE] = bit32.lrotate,
	[Builtins.LBF_BIT32_RROTATE] = bit32.rrotate,
})
local CONST_TYPE_NAMES: { [number]: string } = table.freeze({
	[CT.Nil] = "nil",
	[CT.Boolean] = "boolean",
	[CT.Number] = "number",
	[CT.Vectorf] = "vector",
	[CT.Vectord] = "vector",
	[CT.String] = "string",
})
local function allNums(at: { number }, base: number, n: number): boolean
	for i = 1, n do
		if at[base + i] ~= CT.Number then
			return false
		end
	end
	return true
end
local function foldBuiltinRaw(
	bfid: number,
	at: { number },
	av: { any },
	count: number,
	vecDbl: boolean?,
	argBase: number?
): (number, any)
	local b = argBase or 0
	if UNARY_NUM[bfid] ~= nil then
		if count == 1 and at[b + 1] == CT.Number then
			return CT.Number, UNARY_NUM[bfid](av[b + 1] :: number)
		end
	elseif BINARY_NUM[bfid] ~= nil then
		if count == 2 and allNums(at, b, 2) then
			return CT.Number, BINARY_NUM[bfid](av[b + 1] :: number, av[b + 2] :: number)
		end
	elseif UNARY_BOOL[bfid] ~= nil then
		if count == 1 and at[b + 1] == CT.Number then
			return CT.Boolean, UNARY_BOOL[bfid](av[b + 1] :: number)
		end
	elseif BIT32_SHIFT[bfid] ~= nil then
		if count == 2 and allNums(at, b, 2) then
			local s = bit32S(av[b + 2] :: number)
			if s >= 0 and s < 32 then
				return CT.Number, BIT32_SHIFT[bfid](bit32U(av[b + 1] :: number), s)
			end
		end
	elseif BIT32_ROT[bfid] ~= nil then
		if count == 2 and allNums(at, b, 2) and isInt32(av[b + 2] :: number) then
			return CT.Number, BIT32_ROT[bfid](bit32U(av[b + 1] :: number), bit32.band(bit32S(av[b + 2] :: number), 31))
		end
	elseif bfid == Builtins.LBF_MATH_LDEXP then
		if count == 2 and allNums(at, b, 2) and isInt32(av[b + 2] :: number) then
			return CT.Number, math.ldexp(av[b + 1] :: number, bit32S(av[b + 2] :: number))
		end
	elseif bfid == Builtins.LBF_MATH_LOG then
		if count == 1 and at[b + 1] == CT.Number then
			return CT.Number, math.log(av[b + 1] :: number)
		elseif count == 2 and allNums(at, b, 2) then
			local v1, v2 = av[b + 1] :: number, av[b + 2] :: number
			local r = if v2 == 2.0
				then math.log(v1, 2)
				elseif v2 == 10.0 then math.log10(v1)
				else math.log(v1) / math.log(v2)
			return CT.Number, r
		end
	elseif bfid == Builtins.LBF_MATH_MAX or bfid == Builtins.LBF_MATH_MIN then
		if count >= 1 and allNums(at, b, count) then
			local isMax, r = bfid == Builtins.LBF_MATH_MAX, av[b + 1] :: number
			for i = 2, count do
				local a = av[b + i] :: number
				r = if (isMax and a > r) or (not isMax and a < r) then a else r
			end
			return CT.Number, r
		end
	elseif bfid == Builtins.LBF_MATH_CLAMP or bfid == Builtins.LBF_MATH_LERP then
		if count == 3 and allNums(at, b, 3) then
			local v1, v2, v3 = av[b + 1] :: number, av[b + 2] :: number, av[b + 3] :: number
			if bfid == Builtins.LBF_MATH_LERP then
				return CT.Number, if v3 == 1.0 then v2 else v1 + (v2 - v1) * v3
			elseif v2 <= v3 then
				return CT.Number, if v1 < v2 then v2 elseif v1 > v3 then v3 else v1
			end
		end
	elseif
		bfid == Builtins.LBF_BIT32_BAND
		or bfid == Builtins.LBF_BIT32_BTEST
		or bfid == Builtins.LBF_BIT32_BOR
		or bfid == Builtins.LBF_BIT32_BXOR
	then
		if count >= 1 and allNums(at, b, count) then
			local isAnd = bfid == Builtins.LBF_BIT32_BAND or bfid == Builtins.LBF_BIT32_BTEST
			local isBor, r = bfid == Builtins.LBF_BIT32_BOR, if isAnd then 0xffffffff else 0
			for i = 1, count do
				local u = bit32U(av[b + i] :: number)
				r = if isAnd then bit32.band(r, u) elseif isBor then bit32.bor(r, u) else bit32.bxor(r, u)
			end
			if bfid == Builtins.LBF_BIT32_BTEST then
				return CT.Boolean, r ~= 0
			end
			return CT.Number, r
		end
	elseif bfid == Builtins.LBF_BIT32_EXTRACT or bfid == Builtins.LBF_BIT32_REPLACE then
		local isRep = bfid == Builtins.LBF_BIT32_REPLACE
		local minC = if isRep then 3 else 2
		if count >= minC and allNums(at, b, math.min(count, minC + 1)) then
			local f, w = bit32S(av[b + minC] :: number), if count == minC then 1 else bit32S(av[b + minC + 1] :: number)
			if f >= 0 and w > 0 and f + w <= 32 then
				local u = bit32U(av[b + 1] :: number)
				local r = if isRep then bit32.replace(u, bit32U(av[b + 2] :: number), f, w) else bit32.extract(u, f, w)
				return CT.Number, r
			end
		end
	elseif bfid == Builtins.LBF_TYPE or bfid == Builtins.LBF_TYPEOF then
		local t = if count == 1 then at[b + 1] else 0
		if (bfid == Builtins.LBF_TYPE or (t ~= CT.Vectorf and t ~= CT.Vectord)) and CONST_TYPE_NAMES[t] ~= nil then
			return CT.String, CONST_TYPE_NAMES[t]
		end
	elseif bfid == Builtins.LBF_STRING_BYTE then
		if at[b + 1] == CT.String and (count == 1 or (count == 2 and at[b + 2] == CT.Number)) then
			local s, idx = av[b + 1] :: string, if count == 1 then 1 else bit32S(av[b + 2] :: number)
			if idx > 0 and idx <= #s then
				return CT.Number, string.byte(s, idx)
			end
		end
	elseif bfid == Builtins.LBF_STRING_CHAR then
		if count <= 127 and allNums(at, b, count) then
			for i = 1, count do
				local ch = bit32S(av[b + i] :: number)
				if ch < 0 or ch > 255 then
					return CT.Unknown, nil
				end
				charScratch[i] = ch
			end
			return CT.String, string.char(table.unpack(charScratch, 1, count))
		end
	elseif bfid == Builtins.LBF_STRING_LEN then
		if count == 1 and at[b + 1] == CT.String then
			return CT.Number, #(av[b + 1] :: string)
		end
	elseif bfid == Builtins.LBF_STRING_SUB then
		if count >= 2 and at[b + 1] == CT.String and at[b + 2] == CT.Number and isInt32(av[b + 2] :: number) then
			local s, i1 = av[b + 1] :: string, bit32S(av[b + 2] :: number)
			local len = #s
			local i2 = len
			if count >= 3 then
				if at[b + 3] ~= CT.Number or not isInt32(av[b + 3] :: number) then
					return CT.Unknown, nil
				end
				i2 = bit32S(av[b + 3] :: number)
				i2 += if i2 < 0 then len + 1 else 0
			end
			i1 += if i1 < 0 then len + 1 else 0
			local lo, hi = math.max(i1, 1), math.min(i2, len)
			return CT.String, if hi > 0 and lo <= hi then string.sub(s, lo, hi) else ""
		end
	elseif bfid == Builtins.LBF_VECTOR then
		if count >= 2 and count <= 4 and allNums(at, b, count) then
			local x, y = av[b + 1] :: number, av[b + 2] :: number
			local z = if count >= 3 then av[b + 3] :: number else 0.0
			local w = if count == 4 then av[b + 4] :: number else 0.0
			if vecDbl then
				return CT.Vectord, { x, y, z, w }
			end
			return CT.Vectorf, { roundf(x), roundf(y), roundf(z), roundf(w) }
		end
	end
	return CT.Unknown, nil
end
buffer.writeu32(f32Buf, 0, 0)
buffer.writeu32(f32Buf, 4, 0x7FF80000)
local MATH_CONSTS: { [string]: number } = table.freeze({
	e = 2.71828182845904523536,
	huge = math.huge,
	nan = buffer.readf64(f32Buf, 0),
	phi = 1.61803398874989484820,
	pi = 3.14159265358979323846,
	sqrt2 = 1.41421356237309504880,
	tau = 6.28318530717958647692,
} :: { [string]: number })
local function foldBuiltinMathRaw(index: string): (number, any)
	local v = MATH_CONSTS[index]
	return if v ~= nil then CT.Number else CT.Unknown, v
end
return table.freeze({ foldBuiltinRaw = foldBuiltinRaw, foldBuiltinMathRaw = foldBuiltinMathRaw })
