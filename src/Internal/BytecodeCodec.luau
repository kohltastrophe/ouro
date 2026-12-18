--!strict
--!optimize 2
--!native
-- Bytecode decoding, error payload helpers, instruction unpackers, and hardened binary codec.
-- Upstream Luau is MIT licensed. See ../LICENSE.md and ../UPSTREAM.json.
local D = require("./BytecodeDefs")
local CallerError = require("./CallerError")
local Types = require("../Types")
CallerError.registerSource()
local T, opLengths = D.Tags, D.opLengths
local C_NIL, C_BOOL, C_NUM, C_STR, C_IMP =
	T.LBC_CONSTANT_NIL, T.LBC_CONSTANT_BOOLEAN, T.LBC_CONSTANT_NUMBER, T.LBC_CONSTANT_STRING, T.LBC_CONSTANT_IMPORT
local C_TBL, C_CLOS, C_VEC, C_CLS =
	T.LBC_CONSTANT_TABLE, T.LBC_CONSTANT_CLOSURE, T.LBC_CONSTANT_VECTOR, T.LBC_CONSTANT_CLASS_SHAPE
local C_TBLC, C_VECD = T.LBC_CONSTANT_TABLE_WITH_CONSTANTS, T.LBC_CONSTANT_VECTORD
local LFT_CALL, LFT_CTOR, LPF_INLINABLE =
	D.FeedbackTypes.LFT_CALLTARGET, D.FeedbackTypes.LFT_CONSTRUCT, D.ProtoFlags.LPF_INLINABLE
local MAX_UD = D.Types.LBC_TYPE_TAGGED_USERDATA_END - D.Types.LBC_TYPE_TAGGED_USERDATA_BASE
local BAD_TBL_VAL: { [number]: boolean } =
	table.freeze({ [C_TBL] = true, [C_TBLC] = true, [C_CLOS] = true, [C_CLS] = true, [C_IMP] = true })
local EOF, EOF_STR, NAN_KEY =
	"unexpected EOF in bytecode", "unexpected EOF in string table", "table constant key cannot be NaN"
export type CodecWriter = { buf: buffer, offset: number, cap: number }
local M = {}
function M.insnOp(i: number): number
	return bit32.band(i, 0xff)
end
function M.insnA(i: number): number
	return bit32.band(bit32.rshift(i, 8), 0xff)
end
function M.insnB(i: number): number
	return bit32.band(bit32.rshift(i, 16), 0xff)
end
function M.insnC(i: number): number
	return bit32.band(bit32.rshift(i, 24), 0xff)
end
function M.insnD(i: number): number
	local u = bit32.rshift(i, 16)
	return if u >= 0x8000 then u - 0x10000 else u
end
function M.insnE(i: number): number
	local u = bit32.rshift(i, 8)
	return if u >= 0x800000 then u - 0x1000000 else u
end
function M.decomposeImportId(ids: number): (number, number, number, number)
	local c = bit32.rshift(ids, 30)
	local a = if c > 0 then bit32.band(bit32.rshift(ids, 20), 1023) else -1
	local b = if c > 1 then bit32.band(bit32.rshift(ids, 10), 1023) else -1
	return c, a, b, if c > 2 then bit32.band(ids, 1023) else -1
end
local function guard(cond: any, msg: string)
	if not cond then
		error(msg, 0)
	end
end
function M.encodeError(message: string): string
	if type(message) ~= "string" then
		CallerError.throw("encodeError message must be a string", 2)
	end
	return "\0" .. message
end
function M.decodeError(bytecode: string | buffer): string?
	if type(bytecode) == "buffer" then
		local n = buffer.len(bytecode)
		return if n >= 1 and buffer.readu8(bytecode, 0) == 0 then buffer.readstring(bytecode, 1, n - 1) else nil
	end
	if type(bytecode) ~= "string" then
		CallerError.throw("expected bytecode string or buffer", 2)
	end
	return if #(bytecode :: string) >= 1 and string.byte(bytecode :: string, 1) == 0
		then string.sub(bytecode :: string, 2)
		else nil
end
local function isPlain(v: any): boolean
	return type(v) == "table" and getmetatable(v) == nil
end
local function isValidHook(h: any, key: string): boolean
	return h == nil or type(h) == "function" or (type(h) == "table" and type(h[key]) == "function")
end
local function frzIf(t: any, frz: boolean): any
	return if frz then table.freeze(t) else t
end
local function isU(v: any, hi: number): boolean
	return type(v) == "number" and bit32.bor(v, 0) == v and v <= hi
end
local function checkU(v: any, hi: number, msg: string): number
	guard(isU(v, hi), msg)
	return v
end
local function checkVer(ver: any, tver: any): (number, number)
	local v0, v1, t0, t1 = T.LBC_VERSION_MIN, T.LBC_VERSION_MAX, T.LBC_TYPE_VERSION_MIN, T.LBC_TYPE_VERSION_MAX
	local okV = isU(ver, 255) and ((ver >= v0 and ver <= v1) or ver == T.LBC_VERSION_CLASSES)
	if not okV then
		error(string.format("bytecode version mismatch (expected [%d..%d], got %s)", v0, v1, tostring(ver)), 0)
	end
	if ver < 4 then
		guard(tver == nil or tver == 0, "bytecode type version mismatch")
		return ver, 0
	end
	local okT = isU(tver, 255) and tver >= t0 and tver <= t1
	if not okT then
		error(string.format("bytecode type version mismatch (expected [%d..%d], got %s)", t0, t1, tostring(tver)), 0)
	end
	return ver, tver
end
local function deferStr(def: { number }?, id: number, sizek: number): { number }
	guard(id >= 0 and id < sizek, "invalid string constant reference")
	local d = def or {}
	d[#d + 1] = id
	return d
end
local function checkImport(iid: number, kTypes: { number }, sizek: number, lim: number, def: { number }?): { number }?
	local ic = bit32.rshift(iid, 30)
	guard(ic >= 1 and ic <= 3, "invalid import constant count")
	for s = 20, 30 - ic * 10, -10 do
		local id = bit32.band(bit32.rshift(iid, s), 1023)
		if id < lim then
			guard(kTypes[id + 1] == C_STR, "expected string constant reference")
		else
			def = deferStr(def, id, sizek)
		end
	end
	return def
end
local function checkTblKeyVal(
	kTypes: { number },
	kValues: { any },
	kid: any,
	cidx: any,
	lim: number,
	withC: boolean
): number
	local k = checkU(kid, lim, "invalid table constant key index")
	local kt, kv = kTypes[k + 1], kValues[k + 1]
	if kt == C_NUM then
		guard(kv == kv, NAN_KEY)
	elseif kt == C_VEC or kt == C_VECD then
		guard(kv[1] == kv[1] and kv[2] == kv[2] and kv[3] == kv[3] and (kv[4] == nil or kv[4] == kv[4]), NAN_KEY)
	elseif kt ~= C_STR and kt ~= C_BOOL then
		error("invalid table constant key type", 0)
	end
	if withC then
		local ok = type(cidx) == "number" and math.floor(cidx) == cidx and cidx >= -1 and cidx <= lim
		guard(ok, "invalid table constant value index")
		guard(cidx < 0 or not BAD_TBL_VAL[kTypes[cidx + 1]], "invalid table constant value type")
	end
	return k
end
function M.decodeLineInfo(proto: Types.Proto): ({ number }?, { number }?)
	if type(proto) ~= "table" then
		CallerError.throw("decodeLineInfo expected a Proto table", 2)
	end
	guard(type(proto.code) == "table", "invalid lineinfo bounds")
	local ld = proto.lineData
	if ld == nil then
		return nil, nil
	end
	local n, gap = #proto.code, proto.linegaplog2
	guard(type(ld) == "string" and isU(gap, 31), "invalid lineinfo bounds")
	local iv = if n > 0 then bit32.rshift(n - 1, gap :: number) + 1 else 0
	guard(#(ld :: string) == n + iv * 4, "invalid lineinfo bounds")
	local buf = buffer.fromstring(ld :: string)
	local linfo, absinfo = table.create(n) :: { number }, table.create(iv) :: { number }
	local last, line = 0, 0
	for j = 1, n do
		last = bit32.band(last + buffer.readu8(buf, j - 1), 0xff)
		linfo[j] = last
	end
	for j = 1, iv do
		line += buffer.readi32(buf, n + (j - 1) * 4)
		absinfo[j] = line
	end
	return linfo, absinfo
end
local function rvi(buf: buffer, size: number, off: number): (number, number)
	local b = if off < size then buffer.readu8(buf, off) else error(EOF, 0)
	off += 1
	if b < 128 then
		return b, off
	end
	local res, shift = b - 128, 7
	repeat
		guard(off < size and shift <= 28, if off >= size then EOF else "invalid varint")
		b, off = buffer.readu8(buf, off), off + 1
		local bits = bit32.band(b, 127)
		guard(shift < 28 or bits < 16, "invalid varint")
		res = if shift < 28 then bit32.bor(res, bit32.lshift(bits, shift)) else res + bits * 0x10000000
		shift += 7
	until b < 128
	return res, off
end
local function r8(buf: buffer, size: number, off: number): (number, number)
	guard(off < size, EOF)
	return buffer.readu8(buf, off), off + 1
end
local function optStr(strs: { string }, strN: number, id: number): string?
	if id == 0 then
		return nil
	end
	guard(id <= strN, "invalid string index")
	return strs[id]
end
local function applyCodeHook(code: { number }, n: number, hook: any, enc: boolean): { number }
	local out = if enc then table.create(n) :: { number } else code
	if enc then
		for j = 1, n do
			out[j] = checkU(code[j], 0xffffffff, "invalid instruction in Proto.code")
		end
	end
	if type(hook) == "function" then
		local fn: (number) -> number, j = hook, 1
		while j <= n do
			local insn, op = out[j], bit32.band(out[j], 0xff)
			local newOp = fn(op)
			local opLen = if enc then opLengths[op] else (if isU(newOp, 255) then opLengths[newOp] else nil)
			guard(opLen ~= nil, if enc then "invalid opcode in Proto.code" else "invalid decoded opcode")
			guard(
				type(newOp) == "number" and newOp ~= math.huge and newOp ~= -math.huge and math.floor(newOp) == newOp,
				"invalid encoded opcode"
			)
			guard(not enc or j + (opLen :: number) - 1 <= n, "truncated multi-word instruction")
			out[j], j = bit32.bor(bit32.band(insn, 0xffffff00), bit32.band(newOp, 0xff)), j + (opLen :: number)
		end
	elseif enc then
		hook:encode(out)
		for j = 1, n do
			checkU(out[j], 0xffffffff, "invalid encoded instruction")
		end
	else
		hook:decode(out)
		for j = 1, n do
			checkU(out[j], 0xffffffff, "invalid decoded instruction")
		end
	end
	return out
end
local function readProtoConstants(
	buf: buffer,
	size: number,
	off: number,
	strs: { string },
	strN: number,
	pid: number,
	frz: boolean
): ({ number }, { any }, number)
	local sizek: number
	sizek, off = rvi(buf, size, off)
	guard(sizek <= size - off, EOF)
	local kTypes, kValues = table.create(sizek) :: { number }, table.create(sizek) :: { any }
	local def: { number }? = nil
	local t0, t1, t2, t3: number
	for j = 1, sizek do
		local ktag = if off < size then buffer.readu8(buf, off) else error(EOF, 0)
		off += 1
		kTypes[j] = ktag
		if ktag == C_STR then
			local id = if off < size then buffer.readu8(buf, off) else error(EOF, 0)
			off += 1
			if id >= 128 then
				id, off = rvi(buf, size, off - 1)
			end
			kValues[j] = if id > 0 and id <= strN then strs[id] else error("invalid string index", 0)
		elseif ktag == C_NUM then
			kValues[j] = if off + 8 <= size then buffer.readf64(buf, off) else error(EOF, 0)
			off += 8
		elseif ktag == C_IMP then
			guard(off + 4 <= size, EOF)
			local iid = buffer.readu32(buf, off)
			def, kValues[j], off = checkImport(iid, kTypes, sizek, j - 1, def), iid, off + 4
		elseif ktag == C_TBL or ktag == C_TBLC then
			local withC = ktag == C_TBLC
			t0, off = rvi(buf, size, off)
			guard(t0 * (if withC then 5 else 1) <= size - off, EOF)
			local keys = table.create(t0) :: { number }
			local consts: { number }? = if withC then table.create(t0) :: { number } else nil
			for m = 1, t0 do
				t1, off = rvi(buf, size, off)
				local cidx: number? = nil
				if withC then
					guard(off + 4 <= size, EOF)
					cidx, off = buffer.readi32(buf, off), off + 4
					local cArr = consts :: { number }
					cArr[m] = cidx :: number
				end
				keys[m] = checkTblKeyVal(kTypes, kValues, t1, cidx, j - 2, withC)
			end
			local cs = if withC then frzIf(consts, frz) else nil
			kValues[j] = frzIf({ keys = frzIf(keys, frz), constants = cs, length = t0 }, frz)
		elseif ktag == C_CLOS then
			t0, off = rvi(buf, size, off)
			guard(t0 < pid, "invalid closure constant proto id")
			kValues[j] = t0
		elseif ktag == C_BOOL then
			t0, off = r8(buf, size, off)
			kValues[j] = t0 ~= 0
		elseif ktag == C_VEC or ktag == C_VECD then
			local st = if ktag == C_VECD then 8 else 4
			guard(off + st * 4 <= size, EOF)
			local rf: (buffer, number) -> number = if st == 8 then buffer.readf64 else buffer.readf32
			local v = { rf(buf, off), rf(buf, off + st), rf(buf, off + st * 2), rf(buf, off + st * 3) }
			kValues[j], off = frzIf(v, frz), off + st * 4
		elseif ktag == C_CLS then
			t0, off = rvi(buf, size, off)
			def = deferStr(def, t0, sizek)
			guard(off + 2 <= size, EOF)
			local nPI, nPS = buffer.readu8(buf, off), buffer.readu8(buf, off + 1)
			t1, off = rvi(buf, size, off + 2)
			t2, off = rvi(buf, size, off)
			guard(t1 >= nPI and t2 >= nPS, "invalid class shape private member count")
			local c1, c2 = t1 - nPI, t2 - nPS
			guard(c1 + c2 <= size - off, EOF)
			local lists: { { number } } = {}
			for li = 1, 2 do
				local n = if li == 1 then c1 else c2
				local dst = table.create(n) :: { number }
				for m = 1, n do
					t3, off = rvi(buf, size, off)
					def, dst[m] = deferStr(def, t3, sizek), t3
				end
				lists[li] = frzIf(dst, frz)
			end
			local cls: any = { className = t0, numPrivateInstanceProps = nPI, numPrivateStaticProps = nPS }
			cls.propertyNames, cls.methodNames = lists[1], lists[2]
			kValues[j] = frzIf(cls, frz)
		elseif ktag ~= C_NIL then
			error("Unexpected constant kind: " .. tostring(ktag), 0)
		end
	end
	if def then
		for _, id in def do
			guard(kTypes[id + 1] == C_STR, "expected string constant reference")
		end
	end
	return kTypes, kValues, off
end

local function readProtoDebugInfo(
	buf: buffer,
	size: number,
	off: number,
	strs: { string },
	strN: number,
	sizecode: number,
	nu: number,
	frz: boolean
): (string?, number?, any, { string? }?, number)
	local lineData: string?, linegap: number?, locvars: any, upvalues: { string? }? = nil, nil, nil, nil
	local t0, t1, t2, t3, reg: number
	t0 = if off < size then buffer.readu8(buf, off) else error(EOF, 0)
	off += 1
	if t0 ~= 0 then
		t1 = if off < size then buffer.readu8(buf, off) else error(EOF, 0)
		off += 1
		local nb = sizecode + (if sizecode > 0 then bit32.rshift(sizecode - 1, t1) + 1 else 0) * 4
		if t1 > 31 or nb > size - off then
			error(if t1 > 31 then "invalid lineinfo gap" else EOF, 0)
		end
		linegap, lineData, off = t1, buffer.readstring(buf, off, nb), off + nb
	end
	t0 = if off < size then buffer.readu8(buf, off) else error(EOF, 0)
	off += 1
	if t0 ~= 0 then
		t0, off = rvi(buf, size, off)
		guard(t0 * 4 <= size - off, EOF)
		local lvars: { any } = table.create(t0)
		for j = 1, t0 do
			t1, off = rvi(buf, size, off)
			t2, off = rvi(buf, size, off)
			t3, off = rvi(buf, size, off)
			reg, off = r8(buf, size, off)
			lvars[j] = frzIf({ varname = optStr(strs, strN, t1), startpc = t2, endpc = t3, reg = reg }, frz)
		end
		locvars = frzIf(lvars, frz)
		t0, off = rvi(buf, size, off)
		local okU = t0 == 0 or t0 == nu
		guard(okU and t0 <= size - off, if okU then EOF else "invalid upvalue count")
		if t0 > 0 or nu == 0 then
			local uvals = table.create(t0) :: { string? }
			for j = 1, t0 do
				t1, off = rvi(buf, size, off)
				uvals[j] = optStr(strs, strN, t1)
			end
			upvalues = frzIf(uvals, frz)
		end
	end
	return lineData, linegap, locvars, upvalues, off
end

local function deserializeInternal(data: string | buffer, dec: Types.BytecodeDecoder?, frz: boolean): Types.ProtoModule
	guard(isValidHook(dec, "decode"), "invalid bytecode decoder")
	local dt = type(data)
	guard(dt == "string" or dt == "buffer", "expected bytecode string or buffer")
	local buf = if dt == "string" then buffer.fromstring(data :: string) else data :: buffer
	local size = buffer.len(buf)
	guard(size >= 1, "empty bytecode")
	local ver, off, tver = buffer.readu8(buf, 0), 1, 0
	if ver == 0 then
		error(buffer.readstring(buf, 1, size - 1), 0)
	end
	if ver >= 4 then
		tver, off = r8(buf, size, off)
	end
	ver, tver = checkVer(ver, tver)
	local strN, pCount, mainid, sizecode, linedef, t0, t1: number
	strN, off = rvi(buf, size, off)
	guard(strN <= size - off, EOF)
	local strs = table.create(strN) :: { string }
	for i = 1, strN do
		local len = if off < size then buffer.readu8(buf, off) else error(EOF, 0)
		off += 1
		if len >= 128 then
			len, off = rvi(buf, size, off - 1)
		end
		local s = if len <= size - off then buffer.readstring(buf, off, len) else error(EOF_STR, 0)
		strs[i], off = s, off + len
	end
	local udTypes: { string }? = nil
	if tver == 3 then
		t0, off = r8(buf, size, off)
		local udList: { string }? = if t0 ~= 0 then {} else nil
		while t0 ~= 0 do
			guard(t0 <= MAX_UD, "invalid userdata type index")
			t1, off = rvi(buf, size, off)
			guard(t1 > 0 and t1 <= strN, if t1 == 0 then "invalid userdata type name index" else "invalid string index");
			(udList :: { string })[t0] = strs[t1]
			t0, off = r8(buf, size, off)
		end
		udTypes = if udList then frzIf(udList, frz) else nil
	end
	pCount, off = rvi(buf, size, off)
	guard(pCount <= size - off, EOF)
	local protos = table.create(pCount) :: { Types.Proto }
	local hasTi = ver >= 4 and tver >= 1 and tver <= 3
	local hsz = if hasTi then 6 elseif ver >= 4 then 5 else 4
	for pi = 1, pCount do
		local pid, pSize = pi - 1, 0
		if ver >= 12 then
			pSize, off = rvi(buf, size, off)
		end
		local pStart = off
		if off + hsz > size then
			error(EOF, 0)
		end
		local ms, np = buffer.readu8(buf, off), buffer.readu8(buf, off + 1)
		local nu, va = buffer.readu8(buf, off + 2), buffer.readu8(buf, off + 3) ~= 0
		local flags, typeinfo: string? = if ver >= 4 then buffer.readu8(buf, off + 4) else 0, nil
		if np > ms then
			error("invalid numparams", 0)
		end
		off += hsz
		if hasTi then
			t0 = buffer.readu8(buf, off - 1)
			if t0 > 0 then
				if t0 >= 128 then
					t0, off = rvi(buf, size, off - 1)
				end
				guard(t0 <= size - off, "unexpected EOF in typeinfo")
				typeinfo, off = buffer.readstring(buf, off, t0), off + t0
			end
		end
		sizecode, off = rvi(buf, size, off)
		guard(sizecode * 4 <= size - off, EOF)
		local code = table.create(sizecode) :: { number }
		for j = 1, sizecode do
			code[j], off = buffer.readu32(buf, off), off + 4
		end
		if dec ~= nil then
			applyCodeHook(code, sizecode, dec, false)
		end
		local kTypes, kValues: { any }
		kTypes, kValues, off = readProtoConstants(buf, size, off, strs, strN, pid, frz)
		t0, off = rvi(buf, size, off)
		guard(t0 <= size - off, EOF)
		local p = table.create(t0) :: { number }
		for j = 1, t0 do
			t1, off = rvi(buf, size, off)
			guard(t1 < pid, "invalid child proto id")
			p[j] = t1
		end
		linedef, off = rvi(buf, size, off)
		t0, off = rvi(buf, size, off)
		local debugname = optStr(strs, strN, t0)
		local lineData: string?, linegap: number?, locvars: any, upvalues: { string? }?
		lineData, linegap, locvars, upvalues, off = readProtoDebugInfo(buf, size, off, strs, strN, sizecode, nu, frz)
		guard(ver < 12 or pStart + pSize >= off, "invalid proto size")
		local feedback: { { kind: number, data: number } }? = nil
		local costModelLo: number?, costModelHi: number? = nil, nil
		if ver >= 11 then
			t0, off = rvi(buf, size, off)
			guard(t0 * 2 <= size - off, EOF)
			if t0 > 0 then
				local fb = table.create(t0) :: { { kind: number, data: number } }
				for j = 1, t0 do
					t1, off = r8(buf, size, off)
					guard(t1 == LFT_CALL or t1 == LFT_CTOR, "invalid feedback slot type")
					local fbVal: number
					fbVal, off = rvi(buf, size, off)
					fb[j] = frzIf({ kind = t1, data = fbVal }, frz)
				end
				feedback = frzIf(fb, frz)
			end
		end
		if ver >= 12 then
			if bit32.btest(flags, LPF_INLINABLE) then
				local lo, hi, i = 0, 0, 0
				repeat
					t0, off = r8(buf, size, off)
					guard(i < 9 or (i == 9 and t0 <= 1), "invalid varint")
					local bits, shift = bit32.band(t0, 127), i * 7
					if shift < 32 then
						lo = bit32.bor(lo, bit32.lshift(bits, shift))
						if shift + 7 > 32 then
							hi = bit32.bor(hi, bit32.rshift(bits, 32 - shift))
						end
					else
						hi = bit32.bor(hi, bit32.lshift(bits, shift - 32))
					end
					i += 1
				until t0 < 128
				costModelLo, costModelHi = lo, hi
			end
			local pEnd = pStart + pSize
			guard(pEnd >= off and pEnd <= size, if pEnd < off then "invalid proto size" else EOF)
			off = pEnd
		end
		if frz then
			table.freeze(code)
			table.freeze(kTypes)
			table.freeze(kValues)
			table.freeze(p)
		end
		local proto: any = {
			id = pid,
			maxstacksize = ms,
			numparams = np,
			nups = nu,
			isvararg = va,
			flags = flags,
			code = code,
			kTypes = kTypes,
			kValues = kValues,
			p = p,
			linedefined = linedef,
			debugname = debugname,
			lineData = lineData,
			linegaplog2 = linegap,
			locvars = locvars,
			upvalues = upvalues,
			typeinfo = typeinfo,
			feedback = feedback,
			costModelLo = costModelLo,
			costModelHi = costModelHi,
		}
		protos[pi] = if frz then table.freeze(proto) else proto
	end
	mainid, off = rvi(buf, size, off)
	guard(mainid < pCount, "invalid main proto id")
	guard(off == size, "trailing data in bytecode")
	local m: any = { version = ver, typesversion = tver, mainid = mainid, userdataTypes = udTypes }
	m.strings, m.protos = frzIf(strs, frz), frzIf(protos, frz)
	return frzIf(m, frz) :: Types.ProtoModule
end
local function varIntSize(v: number): number
	local u = if v < 0 then v + 0x100000000 else v
	return if u < 0x80 then 1 elseif u < 0x4000 then 2 elseif u < 0x200000 then 3 elseif u < 0x10000000 then 4 else 5
end
local function wvi(buf: buffer, pos: number, v: number): number
	if v >= 0 and v < 128 then
		buffer.writeu8(buf, pos, v)
		return pos + 1
	end
	local u = if v < 0 then v + 0x100000000 else v
	repeat
		local b = bit32.band(u, 127)
		u = bit32.rshift(u, 7)
		buffer.writeu8(buf, pos, if u > 0 then bit32.bor(b, 128) else b)
		pos += 1
	until u == 0
	return pos
end
function M.writeVarInt64ToBuf(buf: buffer, pos: number, lo: number, hi: number): number
	local curLo, curHi = lo % 0x100000000, hi % 0x100000000
	repeat
		local b = bit32.band(curLo, 127)
		curLo = bit32.bor(bit32.rshift(curLo, 7), bit32.lshift(bit32.band(curHi, 127), 25))
		curHi = bit32.rshift(curHi, 7)
		buffer.writeu8(buf, pos, if curLo ~= 0 or curHi ~= 0 then bit32.bor(b, 128) else b)
		pos += 1
	until curLo == 0 and curHi == 0
	return pos
end
local function newWriter(cap: number?): CodecWriter
	local c = math.max(1, cap or 1024)
	return { buf = buffer.create(c), offset = 0, cap = c }
end
local function ensureBuf(w: CodecWriter, pos: number, need: number): (buffer, number)
	local cap = w.cap
	if pos + need > cap then
		while pos + need > cap do
			cap *= 2
		end
		local nb = buffer.create(cap)
		buffer.copy(nb, 0, w.buf, 0, pos)
		w.buf, w.cap = nb, cap
	end
	return w.buf, cap
end
local packScratchBuf: buffer?, packScratchCap = nil, 0
local function packModuleBytes(h: { number }, s: { string }, b: buffer, po: { number }, pl: { number }, ud: any): string
	local ver, tver, pCount, mainid, strN, hasPSize = h[1], h[2], h[3], h[4], #s, h[1] >= 12
	local total = (if ver >= 4 then 2 else 1) + varIntSize(strN) + varIntSize(pCount) + varIntSize(mainid)
	total += if tver == 3 then 1 else 0
	for i = 1, strN do
		local l = #s[i]
		total += (if l < 128 then 1 else varIntSize(l)) + l
	end
	for k = 1, if tver == 3 and ud then #ud[2] else 0 do
		total += 1 + varIntSize(ud[2][k])
	end
	for i = 1, pCount do
		total += (if hasPSize then varIntSize(pl[i]) else 0) + pl[i]
	end
	local out: buffer
	if total <= 262144 then
		if packScratchBuf == nil or total > packScratchCap then
			local cap = if packScratchCap > 0 then packScratchCap else 1024
			while total > cap do
				cap *= 2
			end
			packScratchBuf, packScratchCap = buffer.create(cap), cap
		end
		out = packScratchBuf :: buffer
	else
		out = buffer.create(total)
	end
	local pos = if ver >= 4 then 2 else 1
	buffer.writeu8(out, 0, bit32.band(ver, 0xff))
	if ver >= 4 then
		buffer.writeu8(out, 1, bit32.band(tver, 0xff))
	end
	pos = wvi(out, pos, strN)
	for i = 1, strN do
		local st = s[i]
		local l = #st
		pos = wvi(out, pos, l)
		buffer.writestring(out, pos, st)
		pos += l
	end
	if tver == 3 then
		for k = 1, if ud then #ud[1] else 0 do
			buffer.writeu8(out, pos, bit32.band(ud[1][k], 0xff))
			pos = wvi(out, pos + 1, ud[2][k])
		end
		buffer.writeu8(out, pos, 0)
		pos += 1
	end
	pos = wvi(out, pos, pCount)
	for i = 1, pCount do
		local plen = pl[i]
		pos = if hasPSize then wvi(out, pos, plen) else pos
		buffer.copy(out, pos, b, po[i], plen)
		pos += plen
	end
	return buffer.readstring(out, 0, wvi(out, pos, mainid))
end
local function writeProtoConstants(
	w: any,
	buf: buffer,
	cap: number,
	pos: number,
	kTypes: { number },
	kValues: { any },
	sizek: number,
	pid: number,
	strMap: { [string]: number },
	intern: (string) -> number
): (buffer, number, number)
	pos = wvi(buf, pos, sizek)
	for j = 1, sizek do
		if pos + 36 > cap then
			buf, cap = ensureBuf(w, pos, 36)
		end
		local ktag, kval = kTypes[j], kValues[j]
		if type(ktag) == "number" then
			buffer.writeu8(buf, pos, ktag)
		end
		pos += 1
		if ktag == C_STR then
			local kstr = if type(kval) == "string" then kval else error("invalid string constant", 0)
			pos = wvi(buf, pos, strMap[kstr] or intern(kstr))
		elseif ktag == C_NUM then
			buffer.writef64(buf, pos, if type(kval) == "number" then kval else error("invalid number constant", 0))
			pos += 8
		elseif ktag == C_BOOL then
			guard(type(kval) == "boolean", "invalid boolean constant")
			buffer.writeu8(buf, pos, if kval then 1 else 0)
			pos += 1
		elseif ktag == C_IMP then
			local iid = checkU(kval, 0xffffffff, "invalid import constant")
			checkImport(iid, kTypes, sizek, sizek, nil)
			buffer.writeu32(buf, pos, iid)
			pos += 4
		elseif ktag == C_CLOS then
			pos = wvi(buf, pos, checkU(kval, pid - 1, "invalid closure constant proto id"))
		elseif ktag == C_VEC or ktag == C_VECD then
			local st = if ktag == C_VECD then 8 else 4
			guard(isPlain(kval), "invalid vector constant")
			local wf: (buffer, number, number) -> () = if st == 8 then buffer.writef64 else buffer.writef32
			for k = 0, 3 do
				local c = if k == 3 and kval[4] == nil then 0 else kval[k + 1]
				guard(type(c) == "number", "invalid vector component")
				wf(buf, pos + k * st, c)
			end
			pos += st * 4
		elseif ktag == C_TBL or ktag == C_TBLC then
			local withC = ktag == C_TBLC
			local okT = isPlain(kval) and isPlain(kval.keys) and (not withC or isPlain(kval.constants))
			guard(okT, "invalid table constant")
			local keys, consts = kval.keys, kval.constants
			local maxL, rawL = if withC then math.min(#keys, #consts) else #keys, kval.length
			local len = checkU(if rawL == nil then maxL else rawL, maxL, "invalid table constant length")
			buf, cap = ensureBuf(w, pos, 5 + len * (if withC then 9 else 5))
			pos = wvi(buf, pos, len)
			for m = 1, len do
				local cidx = if withC then consts[m] else nil
				pos = wvi(buf, pos, checkTblKeyVal(kTypes, kValues, keys[m], cidx, j - 2, withC))
				if withC then
					buffer.writei32(buf, pos, cidx)
					pos += 4
				end
			end
		elseif ktag == C_CLS then
			local okC = isPlain(kval) and isPlain(kval.propertyNames) and isPlain(kval.methodNames)
			guard(okC, "invalid class shape constant")
			local cnid = checkU(kval.className, sizek - 1, "invalid class name ref")
			guard(kTypes[cnid + 1] == C_STR, "expected string constant reference")
			local nPI = checkU(kval.numPrivateInstanceProps or 0, 255, "invalid private prop count")
			local nPS = checkU(kval.numPrivateStaticProps or 0, 255, "invalid private static count")
			local props, methods = kval.propertyNames, kval.methodNames
			buf, cap = ensureBuf(w, pos, 17 + (#props + #methods) * 5)
			pos = wvi(buf, pos, cnid)
			buffer.writeu16(buf, pos, bit32.bor(nPI, bit32.lshift(nPS, 8)))
			pos = wvi(buf, wvi(buf, pos + 2, #props + nPI), #methods + nPS)
			for _, list in { props, methods } do
				for m = 1, #list do
					local id = checkU(list[m], sizek - 1, "invalid class member ref")
					guard(kTypes[id + 1] == C_STR, "expected string constant reference")
					pos = wvi(buf, pos, id)
				end
			end
		elseif ktag ~= C_NIL then
			error("Unexpected constant kind: " .. tostring(ktag), 0)
		end
	end
	return buf, cap, pos
end

local function writeProtoDebugInfo(
	w: any,
	buf: buffer,
	cap: number,
	pos: number,
	locvars: any,
	upvalues: any,
	nu: number,
	internOpt: (any, string) -> number
): (buffer, number, number)
	if locvars == nil and upvalues == nil then
		buffer.writeu8(buf, pos, 0)
		return buf, cap, pos + 1
	end
	guard((locvars == nil or isPlain(locvars)) and (upvalues == nil or isPlain(upvalues)), "invalid debug info")
	local nloc, nup = if locvars then #locvars else 0, if upvalues then nu else 0
	if upvalues then
		for k, v in upvalues :: { [any]: any } do
			guard(isU(k, nu) and k >= 1 and type(v) == "string", "invalid upvalue")
		end
	end
	buf, cap = ensureBuf(w, pos, 16 + nloc * 16 + nup * 5)
	buffer.writeu8(buf, pos, 1)
	pos = wvi(buf, pos + 1, nloc)
	for j = 1, nloc do
		local lv = (locvars :: { any })[j]
		guard(isPlain(lv), "invalid locvar entry")
		pos = wvi(buf, pos, internOpt(lv.varname, "invalid locvar name"))
		pos = wvi(buf, pos, checkU(lv.startpc, 0xffffffff, "invalid locvar startpc"))
		pos = wvi(buf, pos, checkU(lv.endpc, 0xffffffff, "invalid locvar endpc"))
		buffer.writeu8(buf, pos, checkU(lv.reg, 255, "invalid locvar reg"))
		pos += 1
	end
	pos = wvi(buf, pos, nup)
	for j = 1, nup do
		pos = wvi(buf, pos, internOpt((upvalues :: { any })[j], "invalid upvalue name"))
	end
	return buf, cap, pos
end

local function serializeInternal(mod: Types.ProtoModule, enc: Types.BytecodeEncoder?): string
	guard(isPlain(mod), "invalid proto module: metatables are not allowed")
	guard(isValidHook(enc, "encode"), "invalid bytecode encoder")
	local ver, tver = checkVer(mod.version, mod.typesversion)
	guard(isPlain(mod.strings), "invalid strings table")
	local rawStrings, strMap: { [string]: number } = mod.strings, {}
	local strs = table.create(#rawStrings) :: { string }
	for i = 1, #rawStrings do
		local s = rawStrings[i]
		strs[i] = if type(s) == "string" then s else error("invalid string entry", 0)
		strMap[s] = strMap[s] or i
	end
	local function intern(s: string): number
		local id = strMap[s] or (#strs + 1)
		strs[id], strMap[s] = s, id
		return id
	end
	local function internOpt(v: any, msg: string): number
		guard(v == nil or type(v) == "string", msg)
		return if v == nil or v == "" then 0 else (strMap[v] or intern(v))
	end
	guard(isPlain(mod.protos) and #mod.protos > 0, "invalid protos table")
	local protos, pCount = mod.protos, #mod.protos
	local mainid = checkU(mod.mainid, pCount - 1, "invalid main proto id")
	local ud: { { number } }? = nil
	if mod.userdataTypes ~= nil then
		guard(isPlain(mod.userdataTypes), "invalid userdataTypes")
		local indices: { number } = {}
		for idx, name in mod.userdataTypes do
			guard(tver == 3, "userdataTypes requires typesversion 3")
			guard(isU(idx, MAX_UD) and idx >= 1 and type(name) == "string" and #name > 0, "invalid userdata type")
			indices[#indices + 1] = idx
		end
		if #indices > 0 then
			table.sort(indices)
			local nIds = table.create(#indices) :: { number }
			for k = 1, #indices do
				nIds[k] = intern(mod.userdataTypes[indices[k]])
			end
			ud = { indices, nIds }
		end
	end
	local w = newWriter(math.max(1024, pCount * 128))
	local buf, cap, pos = w.buf, w.cap, 0
	local pOffs, pLens = table.create(pCount) :: { number }, table.create(pCount) :: { number }
	local hasTi = ver >= 4 and tver >= 1 and tver <= 3
	for pi = 1, pCount do
		local proto: any, pid = protos[pi], pi - 1
		if type(proto) ~= "table" or getmetatable(proto) ~= nil or (proto.id ~= nil and proto.id ~= pid) then
			error("invalid proto", 0)
		end
		local ms, np, nu, va = proto.maxstacksize, proto.numparams, proto.nups, proto.isvararg
		local flags = if ver >= 4 then (proto.flags or 0) else 0
		local okH = type(ms) == "number" and type(np) == "number" and type(nu) == "number" and type(flags) == "number"
		okH = okH and type(va) == "boolean" and bit32.band(ms, 255) == ms and bit32.band(nu, 255) == nu
		if not (okH and bit32.band(flags, 255) == flags) then
			error("invalid proto header", 0)
		elseif bit32.band(np, 255) ~= np or np > ms then
			error("invalid numparams", 0)
		end
		local rawTi = if hasTi then (proto.typeinfo or "") else ""
		local ti = if type(rawTi) == "string" then rawTi else error("invalid typeinfo", 0)
		local code: any, kTypes: any, kValues: any = proto.code, proto.kTypes, proto.kValues
		local okK = type(kTypes) == "table" and getmetatable(kTypes) == nil and type(kValues) == "table"
		if type(code) ~= "table" or getmetatable(code) ~= nil then
			error("invalid code table", 0)
		elseif not (okK and getmetatable(kValues) == nil) then
			error("invalid constant tables", 0)
		end
		local startOff, sizecode, sizek = pos, #code, #kTypes
		local need = 32 + #ti + sizecode * 4 + sizek * 10
		if pos + need > cap then
			buf, cap = ensureBuf(w, pos, need)
		end
		local hdr = bit32.bor(ms, bit32.lshift(np, 8), bit32.lshift(nu, 16), if va then 0x01000000 else 0)
		buffer.writeu32(buf, pos, hdr)
		pos += 4
		if ver >= 4 then
			buffer.writeu8(buf, pos, flags)
			pos = if hasTi then wvi(buf, pos + 1, #ti) else pos + 1
			if hasTi then
				buffer.writestring(buf, pos, ti)
				pos += #ti
			end
		end
		pos = wvi(buf, pos, sizecode)
		local srcCode = if enc ~= nil then applyCodeHook(code, sizecode, enc, true) else code
		for j = 1, sizecode do
			local insn = srcCode[j]
			local okI = enc ~= nil or (type(insn) == "number" and bit32.bor(insn, 0) == insn)
			buffer.writeu32(buf, pos, if okI then insn else error("invalid instruction in Proto.code", 0))
			pos += 4
		end
		buf, cap, pos = writeProtoConstants(w, buf, cap, pos, kTypes, kValues, sizek, pid, strMap, intern)
		local p: any, lineData, gap = proto.p, proto.lineData, proto.linegaplog2
		if type(p) ~= "table" or getmetatable(p) ~= nil then
			error("invalid child proto table", 0)
		end
		local sizep, nb = #p, 0
		if lineData ~= nil then
			local okG = type(lineData) == "string" and type(gap) == "number" and bit32.band(gap, 31) == gap
			nb = sizecode + (if okG and sizecode > 0 then bit32.rshift(sizecode - 1, gap :: number) + 1 else 0) * 4
			if not (okG and #(lineData :: string) == nb) then
				error("invalid lineinfo bounds", 0)
			end
		elseif gap ~= nil then
			error("invalid lineinfo bounds", 0)
		end
		local pNeed = 32 + sizep * 5 + nb
		if pos + pNeed > cap then
			buf, cap = ensureBuf(w, pos, pNeed)
		end
		pos = wvi(buf, pos, sizep)
		for j = 1, sizep do
			pos = wvi(buf, pos, checkU(p[j], pid - 1, "invalid child proto id"))
		end
		local ld = proto.linedefined
		local okL = type(ld) == "number" and bit32.bor(ld, 0) == ld
		pos = wvi(buf, pos, if okL then ld else error("invalid linedefined", 0))
		local dn = proto.debugname
		pos = wvi(buf, pos, if dn == nil or dn == "" then 0 else internOpt(dn, "invalid debugname"))
		if lineData ~= nil then
			buffer.writeu16(buf, pos, bit32.bor(1, bit32.lshift(gap :: number, 8)))
			buffer.writestring(buf, pos + 2, lineData)
			pos += 2 + nb
		else
			buffer.writeu8(buf, pos, 0)
			pos += 1
		end
		buf, cap, pos = writeProtoDebugInfo(w, buf, cap, pos, proto.locvars, proto.upvalues, nu, internOpt)
		if ver >= 11 then
			local fb: any = proto.feedback
			local fbN = 0
			if fb ~= nil then
				guard(isPlain(fb), "invalid feedback table")
				fbN = #fb
				local count = 0
				for _ in fb do
					count += 1
				end
				guard(count == fbN, "invalid feedback table")
			end
			local inlinable = ver >= 12 and bit32.btest(flags, LPF_INLINABLE)
			local tailNeed = 5 + fbN * 6 + if inlinable then 10 else 0
			if pos + tailNeed > cap then
				buf, cap = ensureBuf(w, pos, tailNeed)
			end
			pos = wvi(buf, pos, fbN)
			for j = 1, fbN do
				local slot = fb[j]
				guard(isPlain(slot), "invalid feedback slot")
				local kind = slot.kind
				guard(kind == LFT_CALL or kind == LFT_CTOR, "invalid feedback slot type")
				local data = checkU(slot.data, 0xffffffff, "invalid feedback slot data")
				buffer.writeu8(buf, pos, kind)
				pos = wvi(buf, pos + 1, data)
			end
			if inlinable then
				local rawLo, rawHi = proto.costModelLo, proto.costModelHi
				local lo = if rawLo == nil then 0 else checkU(rawLo, 0xffffffff, "invalid costModelLo")
				local hi = if rawHi == nil then 0 else checkU(rawHi, 0xffffffff, "invalid costModelHi")
				pos = M.writeVarInt64ToBuf(buf, pos, lo, hi)
			end
		end
		pOffs[pi], pLens[pi] = startOff, pos - startOff
	end
	w.offset = pos
	return packModuleBytes({ ver, tver, pCount, mainid }, strs, buf, pOffs, pLens, ud)
end
local function callCodec<A, B, R>(fn: (A, B, any) -> R, a: A, b: B, c: any): (R?, string?)
	local ok, res = pcall(fn, a, b, c)
	return if ok then res :: R else nil, if ok then nil else tostring(res)
end
function M.deserialize(bytecode: string | buffer, decoder: Types.BytecodeDecoder?): (Types.ProtoModule?, string?)
	local dt = type(bytecode)
	if dt ~= "string" and dt ~= "buffer" then
		CallerError.throw("bad argument #1 to 'deserialize' (string or buffer expected, got " .. dt .. ")", 2)
	elseif not isValidHook(decoder, "decode") then
		CallerError.throw("invalid bytecode decoder", 2)
	end
	return callCodec(deserializeInternal, bytecode, decoder, true)
end
function M.deserializeMutable(bytecode: string | buffer, decoder: Types.BytecodeDecoder?): (Types.ProtoModule?, string?)
	return callCodec(deserializeInternal, bytecode, decoder, false)
end
function M.serialize(protoModule: Types.ProtoModule, encoder: Types.BytecodeEncoder?): (string?, string?)
	if type(protoModule) ~= "table" then
		CallerError.throw(
			"bad argument #1 to 'serialize' (ProtoModule table expected, got " .. type(protoModule) .. ")",
			2
		)
	elseif not isValidHook(encoder, "encode") then
		CallerError.throw("invalid bytecode encoder", 2)
	end
	return callCodec(serializeInternal, protoModule, encoder, nil)
end
M.varIntSize, M.writeVarIntToBuf, M.readVarInt = varIntSize, wvi, rvi
M.applyCodeHook, M.newWriter, M.ensureBuf, M.packModuleBytes = applyCodeHook, newWriter, ensureBuf, packModuleBytes
return table.freeze(M)
