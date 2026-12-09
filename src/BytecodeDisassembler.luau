--!strict
-- Lazy-loaded Luau bytecode disassembler matching upstream BytecodeBuilder.cpp.
-- Upstream Luau is MIT licensed. See ../LICENSE.md and ../UPSTREAM.json.
local BC = require("./BytecodeCodec")
local D = require("./BytecodeDefs")
local CallerError = require("./CallerError")
local Suggest = require("./Suggest")
local Types = require("./Types")
CallerError.registerSource()

local Opcodes, BT = D.Opcodes, D.Types
local band, bnot, btest, lshift, rshift = bit32.band, bit32.bnot, bit32.btest, bit32.lshift, bit32.rshift
local fmt, split = string.format, string.split
local DF = table.freeze({ Code = 1, Lines = 2, Source = 4, Locals = 8, Remarks = 16, Types = 32, Constants = 64 })
local BASE_T = split("nil,boolean,number,string,table,function,thread,userdata,vector,buffer,,class,object,,,any", ",")
local CONST_N = split("nil,boolean,number,string,import,table,closure,vectorf,table_with_constants,,class,vectord", ",")
local CAP_N: { [number]: string } = { [0] = "VAL", [1] = "REF", [2] = "UPVAL" }
local OP_TMPL: { [number]: string } = {}
local SPEC = [[
R%a|LOADNIL CLOSEUPVALS;R%a R%b|MOVE NOT MINUS LENGTH;R%a %d|LOADN;R%a P%d|NEWCLOSURE;%a|PREPVARARGS;R%a U%b|GETUPVAL SETUPVAL;R%a %m|RETURN GETVARARGS;R%a K%b [%Kb] R%c|SUBRK DIVRK;R%a K%d [%Kd]|LOADK DUPCLOSURE;R%a R%b R%c|GETTABLE SETTABLE ADD SUB MUL DIV IDIV MOD POW AND OR CONCAT;R%a R%b K%c [%Kc]|ADDK SUBK MULK DIVK IDIVK MODK POWK ANDK ORK;R%a K%u [%Ku]|GETGLOBAL SETGLOBAL LOADKX;R%a %d [%Kd]|DUPTABLE GETIMPORT;R%a R%b K%u [%Ku]|GETTABLEKS SETTABLEKS NAMECALL;R%a R%b K%y [%Ky]|GETUDATAKS SETUDATAKS NAMECALLUDATA;R%a R%b %p|GETTABLEN SETTABLEN;R%a %m %n|CALL;R%a %m %n [%u]|CALLFB;L%l|JUMP JUMPBACK JUMPX;R%a #%u L%l|CMPPROTO;R%a L%l|JUMPIF JUMPIFNOT FORNPREP FORNLOOP FORGPREP_INEXT FORGPREP_NEXT FORGPREP FINCONSTRUCT
R%a K%z L%l%N [%Kz]|JUMPXEQKN JUMPXEQKS;R%a L%l%N|JUMPXEQKNIL;R%a %1 L%l%N|JUMPXEQKB;%V|CAPTURE;%X L%l|FASTPCALL;R%a R%u L%l|JUMPIFEQ JUMPIFLE JUMPIFLT JUMPIFNOTEQ JUMPIFNOTLE JUMPIFNOTLT;R%a R%b %n [%u]|SETLIST;R%a %b%B|LOADB;R%a L%l %8%I|FORGLOOP;R%a %H %u|NEWTABLE;R%a R%b slot %u|CONSTRUCT;R%a R%b U%c %8|SETPRIVATEFIELD;R%a %E %c K%u [%Ku]|NEWCLASS;R%a R%b %W|NEWCLASSMEMBER;R%a R%b U%c %8 %G|GETPRIVATEFIELD;%a L%l [%F]|FASTCALL;%a R%b L%l [%F]|FASTCALL1;%a R%b R%u L%l [%F]|FASTCALL2;%a R%b K%u L%l [%F] [%Ku]|FASTCALL2K;%a R%b R%8 R%3 L%l [%F]|FASTCALL3]]
for entry in string.gmatch(SPEC, "[^;\n]+") do
	local tmpl, ops = string.match(entry, "^([^|]+)|(.+)$")
	for _, nm in split(ops :: string, " ") do
		OP_TMPL[(Opcodes :: any)["LOP_" .. nm]] = tmpl :: string
	end
end
type Rem = { line: number, text: string }
local M = {}

local function numOr0(v: any): number
	return if type(v) == "number" then v else 0
end
local function strOrE(v: any): string
	return if type(v) == "string" then v else ""
end
local function plainTbl(v: any, w: string): any?
	if type(v) ~= "table" then
		return nil
	elseif getmetatable(v) ~= nil then
		error("invalid proto module: metatables are not allowed in " .. w, 0)
	end
	return v
end
local function resolveShape(cv: any, l: any, w: string): any?
	return if type(cv) == "table" then plainTbl(cv, w) elseif l and type(cv) == "number" then l[cv + 1] else nil
end
local function formatType(self: any, et: number): string
	local tag, opt = band(et, bnot(BT.LBC_TYPE_OPTIONAL_BIT)), if btest(et, BT.LBC_TYPE_OPTIONAL_BIT) then "?" else ""
	if tag >= BT.LBC_TYPE_TAGGED_USERDATA_BASE and tag < BT.LBC_TYPE_TAGGED_USERDATA_END then
		local ud = self.userdataTypes[tag - BT.LBC_TYPE_TAGGED_USERDATA_BASE + 1]
		return (if type(ud) == "table" then ud.name elseif type(ud) == "string" then ud else "userdata") .. opt
	end
	local bt = BASE_T[tag + 1]
	return (if bt and #bt > 0 then bt else fmt("unknown(%d)", tag)) .. opt
end
local function fmtTypeList(self: any, ti: string, from: number, to: number): string
	local ps: { string } = {}
	for i = from, to do
		ps[#ps + 1] = formatType(self, string.byte(ti, i))
	end
	return table.concat(ps, ", ")
end
local function strOf(s: any, cv: any): string
	local sl = s.stringList
	return if type(cv) == "string" then cv elseif sl and type(cv) == "number" then (sl[cv] or "") else ""
end
local dumpK: (self: any, idx: number, v: { [any]: boolean }?, raw: boolean?) -> string
local function escCtrl(ch: string): string
	return fmt("\\x%02X", string.byte(ch))
end
function M.dumpConstantPair(self: any, ct: number, cv: any, v: { [any]: boolean }?): string
	if ct <= 2 then
		return if ct == 0 then "nil" elseif ct == 1 then tostring(not not cv) else fmt("%.17g", numOr0(cv))
	elseif ct == 3 then
		local s = strOf(self, cv)
		return "'" .. string.gsub(string.sub(s, 1, 32), "[%z\1-\31]", escCtrl) .. (if #s >= 32 then "'..." else "'")
	elseif ct == 7 or ct == 11 then
		local vec, f = plainTbl(cv, "vector constant"), if ct == 7 then "%.9g" else "%.17g"
		if not vec or type(vec[1]) ~= "number" or type(vec[2]) ~= "number" or type(vec[3]) ~= "number" then
			return "0, 0, 0"
		end
		local w = if type(vec[4]) == "number" and vec[4] ~= 0 then ", " .. fmt(f, vec[4]) else ""
		return fmt(f, vec[1]) .. ", " .. fmt(f, vec[2]) .. ", " .. fmt(f, vec[3]) .. w
	elseif ct == 4 then
		local seen, key = v or {}, "I:" .. tostring(cv)
		if type(cv) ~= "number" or seen[key] then
			return if seen[key] then "<cycle>" else ""
		end
		seen[key] = true
		local cnt, i0, i1, i2 = BC.decomposeImportId(cv)
		local ids: { any } = { i0, i1, i2 }
		for k = 1, cnt do
			ids[k] = dumpK(self, ids[k], seen, true)
		end
		seen[key] = nil
		return table.concat(ids :: { string }, ".", 1, cnt)
	elseif ct == 5 or ct == 8 then
		local sh, seen = resolveShape(cv, self.tableShapes, "table constant"), v or {}
		local keys = if sh then plainTbl(sh.keys, "table constant keys") else nil
		if not keys or seen[sh] then
			return if keys then "<cycle>" else "{}"
		end
		local cs = if ct == 8 then plainTbl(sh.constants, "table constant values") else nil
		local len = if type(sh.length) == "number" and sh.length >= 0 then math.min(sh.length, #keys) else #keys
		local parts, nK = table.create(len) :: { string }, #self.constTypes
		seen[sh] = true
		for i = 1, len do
			local ks, vi = dumpK(self, keys[i], seen, true), if cs then cs[i] else nil
			parts[i] = if type(vi) == "number" and vi >= 0 and vi < nK then ks .. ": " .. dumpK(self, vi, seen) else ks
		end
		seen[sh] = nil
		return "{" .. table.concat(parts, ", ") .. "}"
	elseif ct == 6 then
		local fn = if type(cv) == "number" then self.functions[cv + 1] else nil
		return if fn and #fn.dumpname > 0 then "'" .. fn.dumpname .. "'" else ""
	elseif ct == 10 then
		local sh, seen = resolveShape(cv, self.classShapes, "class shape constant"), v or {}
		if not sh or seen[sh] then
			return if sh then "class <cycle>" else "class  {\n}"
		end
		seen[sh] = true
		local out: { string } = { "class " .. dumpK(self, sh.className, seen, true) .. " {\n" }
		for _, p in { { sh.propertyNames, "property" }, { sh.methodNames, "method" } } do
			for _, id in (plainTbl(p[1], "class shape " .. p[2] .. "Names") or {}) :: { any } do
				out[#out + 1] = "\t" .. p[2] .. " " .. dumpK(self, id, seen, true) .. "\n"
			end
		end
		seen[sh], out[#out + 1] = nil, "}"
		return table.concat(out)
	end
	return ""
end
function dumpK(self: any, idx: number, v: { [any]: boolean }?, raw: boolean?): string
	local seen, key = v or {}, "K:" .. tostring(idx)
	if type(idx) ~= "number" or idx < 0 or idx >= #self.constTypes or seen[key] then
		return if seen[key] then "<cycle>" else ""
	end
	if raw and self.constTypes[idx + 1] == 3 then
		return strOf(self, self.constVals[idx + 1])
	end
	seen[key] = true
	local out = M.dumpConstantPair(self, self.constTypes[idx + 1], self.constVals[idx + 1], seen)
	seen[key] = nil
	return out
end
local function readInsn(self: any, idx0: number): number
	return if self.insnBuf then buffer.readu32(self.insnBuf, idx0 * 4) else numOr0(self.code[idx0 + 1])
end
function M.dumpInstruction(self: any, idx0: number, label: number): (string, number)
	local insn = readInsn(self, idx0)
	local op, a, b, c, d = BC.insnOp(insn), BC.insnA(insn), BC.insnB(insn), BC.insnC(insn), BC.insnD(insn)
	local aux = if idx0 + 1 < self.insnCount then readInsn(self, idx0 + 1) else 0
	local nm, step, tmpl = D.opcodeNames[op] or "UNKNOWN", D.opLengths[op] or 1, OP_TMPL[op]
	if op == Opcodes.LOP_NOP or not tmpl then
		return (if op == Opcodes.LOP_NOP then fmt("%#08x\n", insn) else nm .. "\n"), step
	end
	local nums: { number } = { a, b, c, d, aux, label, b - 1, c - 1, c + 1, band(aux, 0xff), band(aux, 1) }
	nums[12], nums[13], nums[14] = band(rshift(aux, 8), 0xff), band(aux, 0xffff), band(aux, 0xffffff)
	local fn: any = function(k: string, ch: string): string
		local ni = string.find("abcdulmnp813yz", ch, 1, true)
		if ni then
			return if k == "K" then dumpK(self, nums[ni]) else tostring(nums[ni])
		elseif ch == "W" then
			local s = if b == 1 then fmt("%d [private]", nums[10]) else fmt("[public] [%s]", dumpK(self, aux))
			return fmt("R%d %s", c, s)
		elseif ch == "G" then
			local g = if btest(aux, 256) then "[static]" else "[instance]"
			return g .. (if btest(aux, 512) then " [namecall]" else "")
		end
		return if ch == "N"
			then (if rshift(aux, 31) ~= 0 then " NOT" else "")
			elseif ch == "F" then (D.builtinNames[a] or "")
			elseif ch == "B" then (if c == 0 then "" elseif label >= 0 then " L" .. label else " +" .. c)
			elseif ch == "I" then (if btest(aux, 0x80000000) then " [inext]" else "")
			elseif ch == "H" then tostring(if b == 0 then 0 else lshift(1, b - 1))
			elseif ch == "V" then (CAP_N[a] or "") .. (if a == D.Captures.LCT_UPVAL then " U" else " R") .. b
			elseif ch == "X" then (if a ~= 0 then "xpcall" else "pcall")
			elseif ch == "E" then (if b == 0xff then "no_base" else "R" .. b)
			else ch
	end
	return nm .. " " .. string.gsub(tmpl, "%%(K?)(.)", fn) .. "\n", step
end
local function jumpTarget(op: number, insn: number, i: number): number
	return if D.isJumpD[op]
		then i + 1 + BC.insnD(insn)
		elseif op == Opcodes.LOP_JUMPX then i + 1 + BC.insnE(insn)
		elseif D.isFastCall[op] then i + 2 + BC.insnC(insn)
		elseif D.isSkipC[op] and BC.insnC(insn) ~= 0 then i + 1 + BC.insnC(insn)
		else -1
end
function M.dumpCurrentFunction(self: any): string
	local cf = self.currentFunction
	local func = if cf and cf >= 0 then self.functions[cf + 1] else nil
	if not func then
		return ""
	end
	local df, ld: number = self.dumpFlags, func.linedefined
	local hd = if ld > 0 then fmt(" -- line %d", ld) else ""
	local r: { string } = { fmt("Function %d (%s):%s\n", cf, strOrE(func.dumpname), hd) }
	if btest(df, DF.Types) then
		r[#r + 1] = if #func.typeinfo > 0
			then "(" .. fmtTypeList(self, func.typeinfo, 3, #func.typeinfo) .. ")\n"
			else ""
		for i, et in self.tu do
			r[#r + 1] = fmt("U%d: %s\n", i - 1, formatType(self, et))
		end
		local t = self.tl
		for i = 1, t.count do
			r[#r + 1] = fmt("R%d: %s [from %d to %d]\n", t.regs[i], formatType(self, t.a[i]), t.starts[i], t.ends[i])
		end
	end
	if btest(df, DF.Code) then
		local lb: buffer?, n: number, li, ai, g = self.lineBuf, self.insnCount, self.linfo, self.absinfo, self.linegap
		local labels, i, nextLbl = table.create(n + 1, -1), 0, 0
		while i < n do
			local insn = readInsn(self, i)
			local t = jumpTarget(BC.insnOp(insn), insn, i)
			if t >= 0 and t <= n then
				labels[t + 1] = 0
			end
			i += D.opLengths[BC.insnOp(insn)] or 1
		end
		for pc = 0, n do
			if labels[pc + 1] == 0 then
				labels[pc + 1], nextLbl = nextLbl, nextLbl + 1
			end
		end
		local prevLine, lastSrc, nextRem, remarks = -1, -1, 1, self.debugRemarks
		local srcL: { string }? = if btest(df, DF.Source) then self.dumpSourceLines else nil
		local dLines, dRem = btest(df, DF.Lines), btest(df, DF.Remarks)
		while nextRem <= #remarks and remarks[nextRem].fid ~= cf do
			nextRem += 1
		end
		i = 0
		while i <= n do
			local insn = if i < n then readInsn(self, i) else 0
			local line = if i == n
				then math.huge
				elseif lb then buffer.readi32(lb, i * 4)
				elseif li then (ai[rshift(i, g) + 1] or 0) + (li[i + 1] or 0)
				else 0
			while dRem and nextRem <= #remarks and remarks[nextRem].fid == cf and remarks[nextRem].line <= line do
				r[#r + 1], nextRem = "remark: " .. remarks[nextRem].text .. "\n", nextRem + 1
			end
			if srcL and i < n and line > 0 and line ~= lastSrc and srcL[line] ~= nil then
				r[#r + 1], lastSrc = fmt("%5d: %s\n", line, srcL[line]), line
			end
			r[#r + 1] = if labels[i + 1] ~= -1 then "L" .. labels[i + 1] .. ":\n" else ""
			if i == n then
				break
			end
			if dLines then
				r[#r + 1], prevLine = if line ~= prevLine then fmt("%5d: ", line) else "       ", line
			end
			local str, step = M.dumpInstruction(self, i, labels[jumpTarget(BC.insnOp(insn), insn, i) + 1] or -1)
			r[#r + 1], i = str, i + step
		end
	end
	if btest(df, DF.Locals) then
		local d = self.dl
		for i = 1, if d then d.count else 0 do
			r[#r + 1] = fmt("local %s: R%d [from %d to %d]\n", strOf(self, d.a[i]), d.regs[i], d.starts[i], d.ends[i])
		end
		for _, lv in (self.locvars or {}) :: { any } do
			local l = plainTbl(lv, "locvar entry")
			if l then
				local vn, rg, sp, ep = strOrE(l.varname), numOr0(l.reg), numOr0(l.startpc), numOr0(l.endpc)
				r[#r + 1] = fmt("local %s: R%d [from %d to %d]\n", vn, rg, sp, ep)
			end
		end
		local uvs: any = self.upvalues or self.du
		local uCnt = if self.upvalues then math.max(self.nups, #uvs) elseif uvs then #uvs else 0
		for ui = 1, uCnt do
			r[#r + 1] = fmt("upval %s: U%d\n", strOf(self, uvs[ui]), ui - 1)
		end
	end
	if btest(df, DF.Constants) then
		for i, ct in self.constTypes do
			local cn, cv = CONST_N[(ct :: number) + 1] or "", M.dumpConstantPair(self, ct, self.constVals[i])
			r[#r + 1] = fmt("K%d: %s [%s]\n", i - 1, cn, cv)
		end
	end
	r[#r + 1] = "\n"
	return table.concat(r)
end
local function parseTypeBlob(tb: string, tu: { number }?, tl: any?): string
	local buf, blen, off = buffer.fromstring(tb), #tb, 0
	local function rv(): number
		local ok, v, p = pcall(BC.readVarInt, buf, blen, off)
		off = if ok then p else blen
		return if ok then v else 0
	end
	local rawLen, uCnt, lCnt = rv(), rv(), rv()
	local ti = if rawLen > 0 and off + rawLen <= blen then buffer.readstring(buf, off, rawLen) else ""
	off += #ti
	for ui = 1, if tu then math.min(uCnt, blen - off) else 0 do
		(tu :: { number })[ui], off = buffer.readu8(buf, off), off + 1
	end
	if tl then
		tl.count = 0
		while tl.count < lCnt and off + 2 <= blen do
			local ty, rg = buffer.readu8(buf, off), buffer.readu8(buf, off + 1)
			off += 2
			local spc, c = rv(), tl.count + 1
			tl.count, tl.a[c], tl.regs[c], tl.starts[c], tl.ends[c] = c, ty, rg, spc, spc + rv()
		end
	end
	return ti
end
function M.dumpTypeInfo(self: any): string
	local res: { string }, TF = {}, BT.LBC_TYPE_FUNCTION
	for i, ud in ipairs(self.userdataTypes) do
		res[#res + 1] = fmt("U%d: %s (used %d)\n", i, ud.name, (if ud.used or ud.nameRef ~= 0 then 1 else 0) :: number)
	end
	for i, f in ipairs(self.functions) do
		local ti = if type(f.typeinfo) == "string" then parseTypeBlob(f.typeinfo) else ""
		if #ti > 0 then
			local et, nb: number = string.byte(ti, 1), if #ti >= 2 then string.byte(ti, 2) :: number else 0
			local d = if et == TF
				then "function(" .. fmtTypeList(self, ti, 3, 2 + math.min(nb, #ti - 2)) .. ")"
				else formatType(self, et)
			res[#res + 1] = fmt("%d: %s\n", i - 1, d)
		end
	end
	return table.concat(res)
end
function M.dumpSourceRemarks(self: any): string
	local srcLines, rems, res: { string } = self.dumpSourceLines :: { string }?, self.debugRemarks, {}
	if srcLines == nil then
		for i, r in rems do
			res[i] = r.text .. "\n"
		end
		return table.concat(res)
	end
	local list: { Rem } = {}
	for _, r in rems do
		if r.line > 0 then
			list[#list + 1] = r
		end
	end
	table.sort(list, function(a: Rem, b: Rem): boolean
		return if a.line ~= b.line then a.line < b.line else a.text < b.text
	end)
	local j = 1
	for i, line in srcLines do
		local ind, lastT: string? = string.match(line, "^[ \t]*") or "", nil
		while j <= #list and list[j].line == i do
			if list[j].text ~= lastT then
				res[#res + 1], lastT = ind .. "-- remark: " .. list[j].text .. "\n", list[j].text
			end
			j += 1
		end
		res[#res + 1] = if i < #srcLines then line .. "\n" else line
	end
	return table.concat(res)
end
function M.splitDumpSourceLines(source: string): { string }
	return split(string.gsub(string.gsub(source, "\r\n", "\n"), "\r$", ""), "\n")
end
local function disassembleProtoModule(modAny: any, dumpFlags: number?, source: string?): string
	plainTbl(modAny, "proto module")
	local protos = plainTbl(modAny.protos, "protos") or error("invalid proto module: protos table expected", 0)
	plainTbl(modAny.strings, "strings")
	local flags, pCount, wantL = dumpFlags or DF.Code, #protos, btest(dumpFlags or DF.Code, DF.Locals)
	local fvs: { any }, parts = table.create(pCount), table.create(pCount) :: { string }
	for i = 1, pCount do
		local pt = plainTbl(protos[i], "proto") or {}
		fvs[i] = { dumpname = strOrE(pt.debugname), linedefined = numOr0(pt.linedefined), typeinfo = "" }
	end
	local tl: any = { a = {}, regs = {}, starts = {}, ends = {}, count = 0 }
	local view: any = { dumpFlags = flags, functions = fvs, tl = tl, debugRemarks = {} }
	view.dumpSourceLines = if source then M.splitDumpSourceLines(source) else nil
	view.userdataTypes = plainTbl(modAny.userdataTypes, "userdataTypes") or {}
	for i = 1, pCount do
		local p, fv = (if type(protos[i]) == "table" then protos[i] else {}), fvs[i]
		local code = plainTbl(p.code, "code") or {}
		local rawNups = p.nups
		if rawNups ~= nil then
			if
				type(rawNups) ~= "number"
				or rawNups ~= rawNups
				or rawNups < 0
				or rawNups > 255
				or math.floor(rawNups) ~= rawNups
			then
				error("invalid proto module: nups out of range (0..255)", 0)
			end
		end
		view.currentFunction, view.code, view.insnCount, view.nups =
			i - 1, code, #code, if rawNups ~= nil then rawNups else 0
		view.constTypes, view.constVals = plainTbl(p.kTypes, "kTypes") or {}, plainTbl(p.kValues, "kValues") or {}
		view.tu, view.linfo, view.absinfo, view.linegap, tl.count, fv.typeinfo = {}, nil, nil, 0, 0, ""
		view.locvars = if wantL then plainTbl(p.locvars, "locvars") else nil
		view.upvalues = if wantL then plainTbl(p.upvalues, "upvalues") else nil
		if btest(flags, DF.Lines + DF.Source) and #code > 0 and type(p.lineData) == "string" then
			local okL, li, ai = pcall(BC.decodeLineInfo, p)
			if okL and type(p.linegaplog2) == "number" then
				view.linfo, view.absinfo, view.linegap = li, ai, p.linegaplog2
			end
		end
		if btest(flags, DF.Types) and type(p.typeinfo) == "string" and #p.typeinfo > 0 then
			fv.typeinfo = if modAny.typesversion == 1 then p.typeinfo else parseTypeBlob(p.typeinfo, view.tu, tl)
		end
		parts[i] = M.dumpCurrentFunction(view)
	end
	return table.concat(parts)
end
local function badArg(cond: boolean, msg: string)
	if cond then
		CallerError.throw(msg, 3)
	end
end
local VALID_DIS_OPTS: { [string]: boolean } = table.freeze({ flags = true, source = true, decoder = true }) :: any
function M.disassemble(
	input: string | buffer | Types.ProtoModule,
	dumpFlags: (number | Types.DisassembleOptions)?,
	source: string?,
	decoder: Types.BytecodeDecoder?
): (string?, string?)
	local df: number? = nil
	if type(dumpFlags) == "table" then
		badArg(
			source ~= nil or decoder ~= nil,
			"disassemble options table cannot be combined with positional source or decoder arguments"
		)
		for k in dumpFlags :: { [any]: any } do
			if not VALID_DIS_OPTS[k] then
				CallerError.throw("Unknown disassemble option: " .. tostring(k) .. Suggest.hint(k, VALID_DIS_OPTS), 2)
			end
		end
		local opt = dumpFlags :: Types.DisassembleOptions
		df, source, decoder = opt.flags, opt.source, opt.decoder
	else
		df = dumpFlags :: number?
	end
	badArg(
		df ~= nil and (type(df) ~= "number" or df == math.huge or df == -math.huge or df ~= math.floor(df)),
		"disassemble dumpFlags must be an integer"
	)
	badArg(source ~= nil and type(source) ~= "string", "disassemble source must be a string")
	local isFn = type(decoder) == "function"
		or (type(decoder) == "table" and type((decoder :: any).decode) == "function")
	badArg(decoder ~= nil and not isFn, "disassemble decoder must be a function or { decode = function }")
	local t, mod: any, err: string? = type(input), input, nil
	local badIn = t ~= "string" and t ~= "buffer" and t ~= "table"
	badArg(badIn, "bad argument #1 to 'disassemble' (string, buffer, or ProtoModule expected, got " .. t .. ")")
	badArg(t == "table" and decoder ~= nil, "decoder cannot be used with a ProtoModule")
	if t ~= "table" then
		mod, err = BC.deserialize(input :: string | buffer, decoder)
		if mod == nil then
			return nil, err or "invalid bytecode"
		end
	end
	local ok, res = pcall(disassembleProtoModule, mod, df, source)
	return if ok then res :: string else nil, if ok then nil else tostring(res)
end
return table.freeze(M)
