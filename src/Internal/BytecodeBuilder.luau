--!strict
--!optimize 2
--!native
-- Luau 0.750 BytecodeBuilder port.
-- Upstream Luau is MIT licensed. See ../LICENSE.md and ../UPSTREAM.json.
local BC = require("./BytecodeCodec")
local CallerError = require("./CallerError")
local D = require("./BytecodeDefs")
local Types = require("../Types")

CallerError.registerSource()
local cachedDis: any = nil
local function getDis(): any
	cachedDis = cachedDis or require("./BytecodeDisassembler")
	return cachedDis
end
local Opcodes, opLengths, isJumpD, isSkipC, isFastCall = D.Opcodes, D.opLengths, D.isJumpD, D.isSkipC, D.isFastCall
local T, ProtoFlags, FeedbackTypes, CompilerFlags = D.Tags, D.ProtoFlags, D.FeedbackTypes, D.CompilerFlags
local C_NIL, C_BOOL, C_NUM, C_STR, C_IMP =
	T.LBC_CONSTANT_NIL, T.LBC_CONSTANT_BOOLEAN, T.LBC_CONSTANT_NUMBER, T.LBC_CONSTANT_STRING, T.LBC_CONSTANT_IMPORT
local C_TBL, C_CLOS, C_VEC, C_CLS =
	T.LBC_CONSTANT_TABLE, T.LBC_CONSTANT_CLOSURE, T.LBC_CONSTANT_VECTOR, T.LBC_CONSTANT_CLASS_SHAPE
local C_TBLC, C_VECD = T.LBC_CONSTANT_TABLE_WITH_CONSTANTS, T.LBC_CONSTANT_VECTORD
local LOP_RETURN, LOP_JUMP, LOP_JUMPX = Opcodes.LOP_RETURN, Opcodes.LOP_JUMP, Opcodes.LOP_JUMPX
local insnOp, insnC, insnD = BC.insnOp, BC.insnC, BC.insnD
local varIntSize, wvi, wvi64, newWriter, ensureBuf =
	BC.varIntSize, BC.writeVarIntToBuf, BC.writeVarInt64ToBuf, BC.newWriter, BC.ensureBuf
local kMaxConstantCount, kMaxClosureCount, kMaxTableShapeLength = 2 ^ 23, 2 ^ 15, 32
local DumpFlags =
	table.freeze({ Code = 1, Lines = 2, Source = 4, Locals = 8, Remarks = 16, Types = 32, Constants = 64 })
export type TableShape = { keys: { number }, constants: { number }, length: number, hasConstants: boolean }
export type ClassShape = {
	className: number,
	numPrivateInstanceProps: number?,
	numPrivateStaticProps: number?,
	propertyNames: { number },
	methodNames: { number },
}
export type BytecodeBuilderOptions = { serializeBytes: boolean?, retainProto: boolean?, maxInstructions: number? }
type BufferWriter = BC.CodecWriter
type LocalList = { a: { number }, regs: { number }, starts: { number }, ends: { number }, count: number }
type BuilderState = {
	functions: { any },
	funcOffsets: { number },
	funcLens: { number },
	currentFunction: number,
	mainFunction: number,
	insnBuf: buffer,
	lineBuf: buffer,
	insnCap: number,
	insnCount: number,
	maxInstructions: number,
	totalEmittedInsns: number,
	insnLimit: number,
	constTypes: { number },
	constVals: { any },
	protos: { number },
	jumpSources: { number },
	jumpTargets: { number },
	tableShapes: { TableShape },
	classShapes: { ClassShape },
	hasLongJumps: boolean,
	maps: { { [any]: any } },
	specials: { number },
	dirtyMaps: number,
	stringTable: { [string]: number },
	stringList: { string },
	debugLine: number,
	hasZeroLine: boolean,
	hadUndoEmit: boolean,
	noDebugLines: boolean,
	minLine: number,
	maxLine: number,
	dl: LocalList,
	tl: LocalList,
	du: { number },
	tu: { number },
	userdataTypes: { { name: string, nameRef: number, used: boolean } },
	fbKinds: { number },
	fbData: { number },
	debugRemarks: { { fid: number, line: number, text: string } },
	encoder: any?,
	serializeBytes: boolean,
	retainProto: boolean,
	finalized: boolean,
	funcWriter: BufferWriter?,
	capturedProtos: { Types.Proto }?,
	resolvedProtoModule: Types.ProtoModule?,
	bytecode: string,
	dumpFlags: number,
	dumpSourceLines: { string }?,
	functionTypeInfo: string,
	flags: { [string]: any },
	_clearables: { { any } },
	_resetables: { { any } },
	_funcPool: { any },
	_hdr: { number },
	_funcClean: boolean,
}
local M_CONST, M_NUM, M_STR, M_IMP, M_CLOS, M_TBL, M_PROTO = 1, 2, 3, 4, 5, 6, 7
local EMPTY_SPECIALS = table.freeze({ -1, -1, -1, -1, -1 })
local EMPTY_FROZEN_ARR: any = table.freeze({})
local scratchBuf, lineBaselineScratch: { number } = buffer.create(40), {}
local typeInfoScratch: BufferWriter?, lineScratch: BufferWriter? = nil, nil
local stringHashCache: { [string]: number }, stringHashCacheCount = {}, 0
local M = {}
M.__index = M
M.DumpFlags, M.kMaxConstantCount, M.kMaxClosureCount, M.kMaxTableShapeLength =
	DumpFlags, kMaxConstantCount, kMaxClosureCount, kMaxTableShapeLength
export type BytecodeBuilderImpl = typeof(setmetatable({} :: BuilderState, M))
type Self = BytecodeBuilderImpl
function M.newTableShape(): TableShape
	return { keys = {}, constants = {}, length = 0, hasConstants = false }
end
local function newList(): LocalList
	return { a = {}, regs = {}, starts = {}, ends = {}, count = 0 }
end
local function updateInsnLimit(self: Self)
	local rem = math.max(0, self.maxInstructions - self.totalEmittedInsns)
	self.insnLimit = if self.insnCap < rem then self.insnCap else rem
end
local function checkInsnBudget(self: Self, need: number, rem: number)
	if need > rem then
		local msg = "Exceeded module instruction limit; simplify the code to compile"
		error({ compileError = true, limit = true, line = math.max(1, self.debugLine), message = msg }, 0)
	end
end
local function clearFuncState(self: Self)
	self.insnCount = 0
	local ct = self.constTypes
	local nc = #ct
	if nc > 0 then
		local cv = self.constVals
		if nc <= 16 then
			for i = 1, nc do
				ct[i], cv[i] = nil, nil
			end
		else
			table.clear(ct)
			table.clear(cv)
		end
	end
	local js = self.jumpSources
	local nj = #js
	if nj > 0 then
		local jt = self.jumpTargets
		if nj <= 16 then
			for i = 1, nj do
				js[i], jt[i] = nil, nil
			end
		else
			table.clear(js)
			table.clear(jt)
		end
	end
	if #self.protos > 0 then
		table.clear(self.protos)
	end
	if #self.tableShapes > 0 then
		table.clear(self.tableShapes)
	end
	if #self.classShapes > 0 then
		table.clear(self.classShapes)
	end
	if #self.du > 0 then
		table.clear(self.du)
	end
	if #self.tu > 0 then
		table.clear(self.tu)
	end
	if #self.fbKinds > 0 then
		table.clear(self.fbKinds)
		table.clear(self.fbData)
	end
	local dm = self.dirtyMaps
	if dm ~= 0 then
		for i = 1, 7 do
			if bit32.btest(dm, bit32.lshift(1, i - 1)) then
				table.clear(self.maps[i])
			end
		end
		if bit32.btest(dm, 128) then
			table.move(EMPTY_SPECIALS, 1, 5, 1, self.specials)
		end
		self.dirtyMaps = 0
	end
	self.dl.count, self.tl.count, self.currentFunction, self.hasZeroLine, self.hadUndoEmit = 0, 0, -1, false, false
	self.minLine, self.maxLine, self._funcClean = 0x7fffffff, -0x80000000, true
end
local function applyOptions(self: Self, encoder: any?, flags: { [string]: any }?, opts: BytecodeBuilderOptions?)
	local ser = if opts and opts.serializeBytes ~= nil then opts.serializeBytes else true
	local ret = if opts and opts.retainProto ~= nil then opts.retainProto else false
	local maxI = if opts and opts.maxInstructions ~= nil then opts.maxInstructions else 2_000_000
	local resolved: { [string]: any } = CompilerFlags :: { [string]: any }
	if flags ~= nil then
		resolved = table.clone(resolved)
		for k, v in flags do
			resolved[k] = v
		end
	end
	self.encoder, self.serializeBytes, self.retainProto, self.maxInstructions = encoder, ser, ret, maxI
	self.finalized, self.totalEmittedInsns, self.mainFunction, self.currentFunction = false, 0, -1, -1
	self.hasLongJumps, self.debugLine, self.noDebugLines = false, 0, false
	self.hasZeroLine, self.hadUndoEmit, self.bytecode, self.dumpFlags = false, false, "", 0
	self.minLine, self.maxLine = 0x7fffffff, -0x80000000
	self.dumpSourceLines, self.functionTypeInfo = nil, ""
	self.flags, self.resolvedProtoModule = resolved, nil
	self.capturedProtos = if ret then {} else nil
	if ser and self.funcWriter then
		self.funcWriter.offset = 0
	else
		self.funcWriter = if ser then newWriter(4096) else nil
	end
	updateInsnLimit(self)
end
function M.new(encoder: any?, flags: { [string]: any }?, options: BytecodeBuilderOptions?): Self
	local cap = 256
	local s: any =
		setmetatable({ insnBuf = buffer.create(cap * 4), lineBuf = buffer.create(cap * 4), insnCap = cap }, M)
	local r: { any } = { {}, {}, {}, {}, {}, {}, {} }
	local c: { any } = { {}, {}, {}, {}, {}, {}, {}, {}, {}, {}, {} }
	s.functions, s.funcOffsets, s.funcLens, s.stringTable, s.stringList, s.userdataTypes, s.debugRemarks =
		table.unpack(r)
	s.constTypes, s.constVals, s.tableShapes, s.classShapes, s.protos, s.jumpSources, s.jumpTargets, s.du, s.tu, s.fbKinds, s.fbData =
		table.unpack(c)
	s.maps, s.specials, s.dirtyMaps, s.insnCount = { {}, {}, {}, {}, {}, {}, {} }, table.clone(EMPTY_SPECIALS), 0, 0
	s.dl, s.tl, s._clearables, s._resetables = newList(), newList(), c, r
	s._funcPool, s._hdr, s._funcClean = {}, { 0, 0, 0, 0 }, true
	applyOptions(s, encoder, flags, options)
	return s :: Self
end
function M.reset(self: Self, encoder: any?, options: BytecodeBuilderOptions?)
	local funcs, fpool, foffs, flens = self.functions, self._funcPool, self.funcOffsets, self.funcLens
	local nf, np = #funcs, #fpool
	if nf <= 128 then
		for i = 1, nf do
			if np < 64 then
				np += 1
				fpool[np] = funcs[i]
			end
			funcs[i], foffs[i], flens[i] = nil, nil, nil
		end
	else
		for i = 1, nf do
			if np < 64 then
				np += 1
				fpool[np] = funcs[i]
			end
			funcs[i] = nil
		end
		table.clear(foffs)
		table.clear(flens)
	end
	local sl = self.stringList
	local nsl = #sl
	if nsl > 0 then
		local st = self.stringTable
		if nsl <= 128 then
			for i = 1, nsl do
				st[sl[i]] = nil
				sl[i] = nil
			end
		else
			table.clear(st)
			table.clear(sl)
		end
	end
	if #self.userdataTypes > 0 then
		table.clear(self.userdataTypes)
	end
	if #self.debugRemarks > 0 then
		table.clear(self.debugRemarks)
	end
	if not self._funcClean then
		clearFuncState(self)
	end
	applyOptions(self, encoder, nil, options)
end
function M.setNoDebugLines(self: Self, enabled: boolean)
	self.noDebugLines = enabled
end
function M.beginFunction(self: Self, numparams: number, isvararg: boolean?): number
	assert(self.currentFunction == -1, "already inside a function")
	self._funcClean = false
	updateInsnLimit(self)
	local id = #self.functions
	local fpool = self._funcPool
	local np = #fpool
	local f: any
	if np > 0 then
		f = fpool[np]
		fpool[np] = nil
		f.maxstacksize, f.numparams, f.nups, f.isvararg, f.flags = 0, numparams, 0, isvararg == true, 0
		f.debugname, f.typeinfo, f.dump, f.dumpname, f.linedefined, f.costModelLo, f.costModelHi =
			0, "", "", "", 0, 0, 0
	else
		f = { maxstacksize = 0, numparams = numparams, nups = 0, isvararg = isvararg == true, flags = 0 }
		f.debugname, f.typeinfo, f.dump, f.dumpname, f.linedefined, f.costModelLo, f.costModelHi =
			0, "", "", "", 0, 0, 0
	end
	self.functions[id + 1], self.currentFunction = f, id
	assert(self.insnCount == 0 and #self.constTypes == 0 and #self.protos == 0, "expected clean function state")
	self.hasLongJumps, self.debugLine, self.hasZeroLine, self.hadUndoEmit = false, 0, false, false
	return id
end
local function addStringTableEntry(self: Self, value: string?): number
	if value == nil then
		return 0
	end
	local existing = self.stringTable[value]
	if existing then
		return existing
	end
	local idx = #self.stringList + 1
	self.stringTable[value], self.stringList[idx] = idx, value
	return idx
end
M.addStringTableEntry = addStringTableEntry
local function appendConstant(self: Self, ctype: number, val: any): number
	local id = #self.constTypes
	if id >= kMaxConstantCount then
		return -1
	end
	self.constTypes[id + 1], self.constVals[id + 1] = ctype, val
	return id
end
local function addSpecial(self: Self, slot: number, ctype: number, val: any): number
	local existing = self.specials[slot]
	if existing >= 0 then
		return existing
	end
	local id = appendConstant(self, ctype, val)
	if id >= 0 then
		self.specials[slot], self.dirtyMaps = id, bit32.bor(self.dirtyMaps, 128)
	end
	return id
end
local function addMapped(self: Self, mapIdx: number, ctype: number, key: any, val: any): number
	local map = self.maps[mapIdx]
	local existing = map[key]
	if existing ~= nil then
		return existing
	end
	local id = appendConstant(self, ctype, val)
	if id >= 0 then
		map[key], self.dirtyMaps = id, bit32.bor(self.dirtyMaps, bit32.lshift(1, mapIdx - 1))
	end
	return id
end
function M.addConstantNil(self: Self): number
	return addSpecial(self, 1, C_NIL, false)
end
function M.addConstantBoolean(self: Self, value: boolean): number
	return addSpecial(self, if value then 2 else 3, C_BOOL, value)
end
function M.addConstantNumber(self: Self, value: number): number
	if value == value then
		if value == 0 then
			local neg = 1 / value < 0
			return addSpecial(self, if neg then 5 else 4, C_NUM, if neg then value else 0)
		end
		return addMapped(self, M_NUM, C_NUM, value, value)
	end
	buffer.writeu8(scratchBuf, 0, C_NUM)
	buffer.writef64(scratchBuf, 1, value)
	return addMapped(self, M_CONST, C_NUM, buffer.readstring(scratchBuf, 0, 9), value)
end
local function addConstVector(self: Self, dbl: boolean, x: number, y: number, z: number, w: number?): number
	local wz, ct, st, b = w or 0, if dbl then C_VECD else C_VEC, if dbl then 8 else 4, scratchBuf
	local wf: (buffer, number, number) -> () = if dbl then buffer.writef64 else buffer.writef32
	buffer.writeu8(b, 0, ct)
	wf(b, 1, x)
	wf(b, 1 + st, y)
	wf(b, 1 + st * 2, z)
	wf(b, 1 + st * 3, wz)
	local key = buffer.readstring(b, 0, 1 + st * 4)
	if self.maps[M_CONST][key] ~= nil then
		return self.maps[M_CONST][key]
	end
	local vec = { x, y, z, wz }
	if not dbl then
		for k = 0, 3 do
			vec[k + 1] = buffer.readf32(b, 1 + k * 4)
		end
	end
	return addMapped(self, M_CONST, ct, key, vec)
end
function M.addConstantVectorf(self: Self, x: number, y: number, z: number, w: number?): number
	return addConstVector(self, false, x, y, z, w)
end
function M.addConstantVectord(self: Self, x: number, y: number, z: number, w: number?): number
	return addConstVector(self, true, x, y, z, w)
end
local function addConstantStringRef(self: Self, strRef: number): number
	return addMapped(self, M_STR, C_STR, strRef, strRef)
end
M.addConstantStringRef = addConstantStringRef
function M.addConstantString(self: Self, value: string): number
	return addConstantStringRef(self, addStringTableEntry(self, value))
end
function M.addImport(self: Self, iid: number): number
	return addMapped(self, M_IMP, C_IMP, iid, iid)
end
function M.addConstantClosure(self: Self, fid: number): number
	return addMapped(self, M_CLOS, C_CLOS, fid, fid)
end

local function mul32(a: number, b: number): number
	return (bit32.band(a, 0xffff) * b + bit32.band(bit32.rshift(a, 16) * b, 0xffff) * 65536) % 4294967296
end
local function shapeMatches(ex: TableShape, keys: { number }, consts: { number }?, len: number, hasC: boolean): boolean
	if ex.length ~= len or ex.hasConstants ~= hasC then
		return false
	end
	local ek, ec = ex.keys, ex.constants
	for i = 1, len do
		if ek[i] ~= keys[i] or (hasC and ec[i] ~= (consts :: { number })[i]) then
			return false
		end
	end
	return true
end
function M.addConstantTable(self: Self, shape: TableShape): number
	local len, hasC, keys, consts = shape.length, shape.hasConstants == true, shape.keys, shape.constants
	local h = mul32(bit32.bxor(mul32(bit32.bxor(2166136261, len), 16777619), if hasC then 1 else 0), 16777619)
	for i = 1, len do
		h = mul32(bit32.bxor(h, bit32.band(keys[i], 0xffffffff)), 16777619)
	end
	for i = 1, if hasC and consts then len else 0 do
		h = mul32(bit32.bxor(h, bit32.band((consts :: { number })[i], 0xffffffff)), 16777619)
	end
	local tsMap, shapes, constVals = self.maps[M_TBL], self.tableShapes, self.constVals
	local bucket = tsMap[h]
	if type(bucket) == "number" then
		if shapeMatches(shapes[(constVals[bucket + 1] :: number) + 1], keys, consts, len, hasC) then
			return bucket
		end
	elseif bucket ~= nil then
		for _, cid in bucket :: { number } do
			if shapeMatches(shapes[(constVals[cid + 1] :: number) + 1], keys, consts, len, hasC) then
				return cid
			end
		end
	end
	local sIdx = #shapes
	local cid = appendConstant(self, if hasC then C_TBLC else C_TBL, sIdx)
	if cid < 0 then
		return -1
	end
	local kc = table.move(keys, 1, len, 1, table.create(len) :: { number })
	local cc = if hasC and consts then table.move(consts, 1, len, 1, table.create(len) :: { number }) else {}
	shapes[sIdx + 1] = { keys = kc, constants = cc, length = len, hasConstants = hasC }
	if bucket == nil then
		tsMap[h] = cid
	elseif type(bucket) == "number" then
		tsMap[h] = { bucket, cid }
	else
		table.insert(bucket :: { number }, cid)
	end
	self.dirtyMaps = bit32.bor(self.dirtyMaps, bit32.lshift(1, M_TBL - 1))
	return cid
end
function M.addClassShape(self: Self, sh: ClassShape): number
	local sIdx = #self.classShapes
	local cid = appendConstant(self, C_CLS, sIdx)
	if cid < 0 then
		return -1
	end
	local c: ClassShape = {
		className = sh.className,
		propertyNames = table.clone(sh.propertyNames),
		methodNames = table.clone(sh.methodNames),
	}
	c.numPrivateInstanceProps, c.numPrivateStaticProps = sh.numPrivateInstanceProps or 0, sh.numPrivateStaticProps or 0
	self.classShapes[sIdx + 1] = c
	return cid
end
function M.addChildFunction(self: Self, fid: number): number
	local pMap = self.maps[M_PROTO]
	if pMap[fid] ~= nil then
		return pMap[fid]
	end
	local pid = #self.protos
	if pid >= kMaxClosureCount then
		return -1
	end
	pMap[fid], self.protos[pid + 1], self.dirtyMaps = pid, fid, bit32.bor(self.dirtyMaps, bit32.lshift(1, M_PROTO - 1))
	return pid
end
function M.getTotalInsnCount(self: Self): number
	return self.totalEmittedInsns + self.insnCount
end
local function ensureInsnCap(self: Self, need: number)
	local rem = self.maxInstructions - self.totalEmittedInsns
	checkInsnBudget(self, need, rem)
	local cap = self.insnCap
	if need > cap then
		while need > cap do
			cap *= 2
		end
		cap = math.min(cap, rem)
		local nInsn, nLine, bytes = buffer.create(cap * 4), buffer.create(cap * 4), self.insnCount * 4
		if bytes > 0 then
			buffer.copy(nInsn, 0, self.insnBuf, 0, bytes)
			if not self.noDebugLines then
				buffer.copy(nLine, 0, self.lineBuf, 0, bytes)
			end
		end
		self.insnBuf, self.lineBuf, self.insnCap = nInsn, nLine, cap
	end
	self.insnLimit = if self.insnCap < rem then self.insnCap else rem
end
function M.emitABC(self: Self, opc: number, a: number, b: number, c: number)
	local idx = self.insnCount
	local nextN = idx + 1
	if nextN > self.insnLimit then
		ensureInsnCap(self, nextN)
	end
	local off = idx * 4
	local insn = bit32.bor(
		bit32.band(opc, 0xff),
		bit32.lshift(bit32.band(a, 0xff), 8),
		bit32.lshift(bit32.band(b, 0xff), 16),
		bit32.lshift(bit32.band(c, 0xff), 24)
	)
	buffer.writeu32(self.insnBuf, off, insn)
	if not self.noDebugLines then
		local line = self.debugLine
		buffer.writei32(self.lineBuf, off, line)
		if line == 0 then
			self.hasZeroLine = true
		else
			if line < self.minLine then
				self.minLine = line
			end
			if line > self.maxLine then
				self.maxLine = line
			end
		end
	end
	self.insnCount = nextN
end
function M.emitABCAux(self: Self, opc: number, a: number, b: number, c: number, aux: number)
	local idx = self.insnCount
	local nextN = idx + 2
	if nextN > self.insnLimit then
		ensureInsnCap(self, nextN)
	end
	local off = idx * 4
	local ibuf = self.insnBuf
	buffer.writeu32(
		ibuf,
		off,
		bit32.bor(
			bit32.band(opc, 0xff),
			bit32.lshift(bit32.band(a, 0xff), 8),
			bit32.lshift(bit32.band(b, 0xff), 16),
			bit32.lshift(bit32.band(c, 0xff), 24)
		)
	)
	buffer.writeu32(ibuf, off + 4, aux % 0x100000000)
	if not self.noDebugLines then
		local line, lbuf = self.debugLine, self.lineBuf
		buffer.writei32(lbuf, off, line)
		buffer.writei32(lbuf, off + 4, line)
		if line == 0 then
			self.hasZeroLine = true
		else
			if line < self.minLine then
				self.minLine = line
			end
			if line > self.maxLine then
				self.maxLine = line
			end
		end
	end
	self.insnCount = nextN
end
function M.emitAD(self: Self, opc: number, a: number, d: number)
	local idx = self.insnCount
	local nextN = idx + 1
	if nextN > self.insnLimit then
		ensureInsnCap(self, nextN)
	end
	local off = idx * 4
	buffer.writeu32(
		self.insnBuf,
		off,
		bit32.bor(bit32.band(opc, 0xff), bit32.lshift(bit32.band(a, 0xff), 8), bit32.lshift(bit32.band(d, 0xffff), 16))
	)
	if not self.noDebugLines then
		local line = self.debugLine
		buffer.writei32(self.lineBuf, off, line)
		if line == 0 then
			self.hasZeroLine = true
		else
			if line < self.minLine then
				self.minLine = line
			end
			if line > self.maxLine then
				self.maxLine = line
			end
		end
	end
	self.insnCount = nextN
end
function M.emitE(self: Self, opc: number, e: number)
	local idx = self.insnCount
	local nextN = idx + 1
	if nextN > self.insnLimit then
		ensureInsnCap(self, nextN)
	end
	local off = idx * 4
	buffer.writeu32(self.insnBuf, off, bit32.bor(bit32.band(opc, 0xff), bit32.lshift(bit32.band(e, 0xffffff), 8)))
	if not self.noDebugLines then
		local line = self.debugLine
		buffer.writei32(self.lineBuf, off, line)
		if line == 0 then
			self.hasZeroLine = true
		else
			if line < self.minLine then
				self.minLine = line
			end
			if line > self.maxLine then
				self.maxLine = line
			end
		end
	end
	self.insnCount = nextN
end
function M.emitAux(self: Self, aux: number)
	local idx = self.insnCount
	local nextN = idx + 1
	if nextN > self.insnLimit then
		ensureInsnCap(self, nextN)
	end
	local off = idx * 4
	buffer.writeu32(self.insnBuf, off, aux % 0x100000000)
	if not self.noDebugLines then
		local line = self.debugLine
		buffer.writei32(self.lineBuf, off, line)
		if line == 0 then
			self.hasZeroLine = true
		else
			if line < self.minLine then
				self.minLine = line
			end
			if line > self.maxLine then
				self.maxLine = line
			end
		end
	end
	self.insnCount = nextN
end
local function pushLocal(list: LocalList, a: number, reg: number, spc: number, epc: number)
	local c = list.count + 1
	list.count, list.a[c], list.regs[c], list.starts[c], list.ends[c] = c, a, reg, spc, epc
end
local function compactLocals(list: LocalList, oldSize: number)
	local a, r, s, e, w = list.a, list.regs, list.starts, list.ends, 0
	for i = 1, list.count do
		if s[i] ~= oldSize then
			w += 1
			a[w], r[w], s[w], e[w] = a[i], r[i], s[i], if e[i] == oldSize then oldSize - 1 else e[i]
		end
	end
	list.count = w
end
local function remapRanges(list: LocalList, remap: { number })
	local s, e = list.starts, list.ends
	for i = 1, list.count do
		local sp, ep = s[i], e[i]
		e[i], s[i] = if sp ~= ep then remap[ep] + 1 else remap[ep + 1], remap[sp + 1]
	end
end
function M.undoEmit(self: Self, opc: number)
	local oldSize = self.insnCount
	local ok = oldSize > 0 and insnOp(buffer.readu32(self.insnBuf, (oldSize - 1) * 4)) == opc and opLengths[opc] == 1
	assert(ok, "invalid undoEmit")
	compactLocals(self.dl, oldSize)
	compactLocals(self.tl, oldSize)
	self.insnCount, self.hadUndoEmit = oldSize - 1, true
end
function M.emitLabel(self: Self): number
	return self.insnCount
end
function M.patchJumpD(self: Self, jumpLabel: number, targetLabel: number): boolean
	assert(jumpLabel < self.insnCount and targetLabel <= self.insnCount, "jump label out of bounds")
	local off, insnBuf = jumpLabel * 4, self.insnBuf
	local insn = buffer.readu32(insnBuf, off)
	assert(isJumpD[insnOp(insn)] and insnD(insn) == 0, "expected unpatched JumpD")
	local d = targetLabel - jumpLabel - 1
	if d >= -32768 and d <= 32767 then
		buffer.writeu32(insnBuf, off, bit32.bor(bit32.band(insn, 0xffff), bit32.lshift(bit32.band(d, 0xffff), 16)))
	elseif math.abs(d) < 2 ^ 23 then
		self.hasLongJumps = true
	else
		return false
	end
	local idx = #self.jumpSources + 1
	self.jumpSources[idx], self.jumpTargets[idx] = jumpLabel, targetLabel
	return true
end
function M.patchSkipC(self: Self, jumpLabel: number, targetLabel: number): boolean
	assert(jumpLabel < self.insnCount, "jumpLabel out of bounds")
	local off, insnBuf = jumpLabel * 4, self.insnBuf
	local insn = buffer.readu32(insnBuf, off)
	local op = insnOp(insn)
	assert((isSkipC[op] or isFastCall[op]) and insnC(insn) == 0, "expected unpatched SkipC or FastCall")
	local d = targetLabel - jumpLabel - 1
	if d < 0 or d > 255 then
		return false
	end
	buffer.writeu32(insnBuf, off, bit32.bor(bit32.band(insn, 0x00ffffff), bit32.lshift(bit32.band(d, 0xff), 24)))
	return true
end
function M.patchAux(self: Self, auxLabel: number, value: number)
	local ok = auxLabel < self.insnCount and buffer.readu32(self.insnBuf, auxLabel * 4) == 0xDEADBEEF
	assert(ok, "expected dummy 0xDEADBEEF aux")
	buffer.writeu32(self.insnBuf, auxLabel * 4, value % 0x100000000)
end
function M.foldJumps(self: Self)
	if self.hasLongJumps then
		return
	end
	local insnBuf, insnCount, jSrc, jDst = self.insnBuf, self.insnCount, self.jumpSources, self.jumpTargets
	for idx = 1, #jSrc do
		local jl, off = jSrc[idx], jSrc[idx] * 4
		local insn = buffer.readu32(insnBuf, off)
		local tl = jl + 1 + insnD(insn)
		local ti = if tl >= 0 and tl < insnCount then buffer.readu32(insnBuf, tl * 4) else nil
		while ti and insnOp(ti) == LOP_JUMP and insnD(ti) >= 0 do
			tl += 1 + insnD(ti)
			ti = if tl >= 0 and tl < insnCount then buffer.readu32(insnBuf, tl * 4) else nil
		end
		local d = tl - jl - 1
		if insnOp(insn) == LOP_JUMP and ti and insnOp(ti) == LOP_RETURN then
			buffer.writeu32(insnBuf, off, ti)
		elseif d >= -32768 and d <= 32767 then
			buffer.writeu32(insnBuf, off, bit32.bor(bit32.band(insn, 0xffff), bit32.lshift(bit32.band(d, 0xffff), 16)))
		end
		jDst[idx] = tl
	end
end
function M.expandJumps(self: Self): boolean
	if not self.hasLongJumps then
		return false
	end
	local insnBuf, lineBuf, insnCount, jSrc, jDst =
		self.insnBuf, self.lineBuf, self.insnCount, self.jumpSources, self.jumpTargets
	local jCount = #jSrc
	if jCount > 1 then
		local ord = table.create(jCount) :: { number }
		for k = 1, jCount do
			ord[k] = k
		end
		table.sort(ord, function(a: number, b: number): boolean
			return jSrc[a] < jSrc[b]
		end)
		local s2, d2 = table.create(jCount) :: { number }, table.create(jCount) :: { number }
		for k = 1, jCount do
			s2[k], d2[k] = jSrc[ord[k]], jDst[ord[k]]
		end
		jSrc, jDst = s2, d2
	end
	local remap: { number }, acc = table.create(insnCount + 1, 0), 0
	for idx = 1, jCount do
		local jl = jSrc[idx]
		assert(isJumpD[insnOp(buffer.readu32(insnBuf, jl * 4))], "jump instruction must be AD-format")
		if math.abs(jDst[idx] - jl - 1) > 10921 then
			remap[jl + 1] += 2
		end
	end
	for i = 1, insnCount do
		acc += remap[i]
		remap[i] = (i - 1) + acc
	end
	remap[insnCount + 1] = if insnCount > 0 then remap[insnCount] + 1 else 0
	for idx = 1, jCount do
		local nt = remap[(if jDst[idx] < insnCount then jDst[idx] else insnCount) + 1]
		if math.abs(nt - remap[jSrc[idx] + 1] - 1) + 1 >= 2 ^ 23 then
			return true
		end
	end
	local estSize, rem = remap[insnCount + 1], self.maxInstructions - self.totalEmittedInsns
	checkInsnBudget(self, estSize, rem)
	local nCap = math.max(self.insnCap, math.max(1, estSize))
	local nInsn, nLine, nCount, curJ, i = buffer.create(nCap * 4), buffer.create(nCap * 4), 0, 1, 0
	while i < insnCount do
		local insn = buffer.readu32(insnBuf, i * 4)
		local oplen, startW = assert(opLengths[insnOp(insn)], "unknown opcode length"), 0
		if curJ <= jCount and jSrc[curJ] == i then
			local jt = jDst[curJ]
			local nt, line, o =
				remap[(if jt < insnCount then jt else insnCount) + 1], buffer.readi32(lineBuf, i * 4), nCount * 4
			if math.abs(jt - i - 1) > 10921 then
				buffer.writeu32(nInsn, o, bit32.bor(LOP_JUMP, 0x10000))
				local jx = bit32.bor(LOP_JUMPX, bit32.lshift(bit32.band(nt - nCount - 2, 0xffffff), 8))
				buffer.writeu32(nInsn, o + 4, jx)
				buffer.writeu32(nInsn, o + 8, bit32.bor(bit32.band(insn, 0xffff), 0xfffe0000))
				buffer.writei32(nLine, o, line)
				buffer.writei32(nLine, o + 4, line)
				buffer.writei32(nLine, o + 8, line)
				nCount += 3
			else
				local d = nt - nCount - 1
				assert(d >= -32768 and d <= 32767, "jump offset out of range")
				buffer.writeu32(nInsn, o, bit32.bor(bit32.band(insn, 0xffff), bit32.lshift(bit32.band(d, 0xffff), 16)))
				buffer.writei32(nLine, o, line)
				nCount += 1
			end
			startW, curJ = 1, curJ + 1
		end
		for j = startW, oplen - 1 do
			buffer.writeu32(nInsn, nCount * 4, buffer.readu32(insnBuf, (i + j) * 4))
			buffer.writei32(nLine, nCount * 4, buffer.readi32(lineBuf, (i + j) * 4))
			nCount += 1
		end
		i += oplen
	end
	self.insnBuf, self.lineBuf, self.insnCap, self.insnCount = nInsn, nLine, nCap, nCount
	self.insnLimit = if nCap < rem then nCap else rem
	remapRanges(self.dl, remap)
	remapRanges(self.tl, remap)
	for k = 1, #self.fbKinds do
		if self.fbKinds[k] == FeedbackTypes.LFT_CALLTARGET then
			self.fbData[k] = remap[self.fbData[k] + 1]
		end
	end
	return false
end

function M.setMainFunction(self: Self, fid: number)
	assert(fid >= 0 and fid < #self.functions, "invalid main function id")
	self.mainFunction = fid
end
function M.setDebugFunctionName(self: Self, name: string?)
	local func = self.functions[self.currentFunction + 1]
	func.debugname = if not name or #name == 0 then 0 else addStringTableEntry(self, name)
	if self.dumpFlags ~= 0 then
		func.dumpname = name or ""
	end
end
function M.setDebugFunctionLineDefined(self: Self, line: number)
	self.functions[self.currentFunction + 1].linedefined = line
end
function M.setDebugLine(self: Self, line: number)
	self.debugLine = line
end
function M.pushDebugLocal(self: Self, name: string?, reg: number, spc: number, epc: number)
	pushLocal(self.dl, if not name or #name == 0 then 0 else addStringTableEntry(self, name), reg, spc, epc)
end
function M.pushDebugUpval(self: Self, name: string?)
	self.du[#self.du + 1] = if not name or #name == 0 then 0 else addStringTableEntry(self, name)
end
function M.getInstructionCount(self: Self): number
	return self.insnCount
end
function M.pushLocalTypeInfo(self: Self, ty: number, reg: number, spc: number, epc: number)
	pushLocal(self.tl, ty, reg, spc, epc)
end
function M.pushUpvalTypeInfo(self: Self, ty: number)
	self.tu[#self.tu + 1] = ty
end
function M.setFunctionTypeInfo(self: Self, value: string)
	self.functionTypeInfo = value
end
function M.addUserdataType(self: Self, name: string): number
	local idx = #self.userdataTypes
	self.userdataTypes[idx + 1] = { name = name, nameRef = 0, used = false }
	return idx
end
function M.useUserdataType(self: Self, index: number)
	local ud = self.userdataTypes[index + 1]
	if ud ~= nil then
		ud.used = true
	end
end
function M.addCallTargetSlot(self: Self, pc: number): number
	local c = #self.fbKinds
	self.fbKinds[c + 1], self.fbData[c + 1] = FeedbackTypes.LFT_CALLTARGET, pc
	return c
end
function M.addConstructSlot(self: Self, tableShapeCid: number): number
	local c = #self.fbKinds
	self.fbKinds[c + 1], self.fbData[c + 1] = FeedbackTypes.LFT_CONSTRUCT, tableShapeCid
	return c
end
function M.needsDebugRemarks(self: Self): boolean
	return bit32.btest(self.dumpFlags, DumpFlags.Remarks)
end
function M.addDebugRemark(self: Self, format: string, ...: any)
	if not bit32.btest(self.dumpFlags, DumpFlags.Remarks) then
		return
	end
	local txt = if select("#", ...) > 0 then string.format(format, ...) else format
	self.debugRemarks[#self.debugRemarks + 1] = { fid = self.currentFunction, line = self.debugLine, text = txt }
end

local function log2(v: number): number
	return if v <= 1 then 0 else 31 - bit32.countlz(v)
end
local function writeLineInfo(self: Self, writer: BufferWriter): (number, number, number)
	local lineBuf, n, baseline = self.lineBuf, self.insnCount, lineBaselineScratch
	assert(n > 0, "lines cannot be empty")
	local span, single = 0x1000000, false
	if
		not self.hadUndoEmit
		and not self.hasLongJumps
		and self.minLine <= self.maxLine
		and self.maxLine - self.minLine <= 255
	then
		baseline[1], single = self.minLine, true
	else
		local off = 0
		while off < n do
			local j, lo = off, buffer.readi32(lineBuf, off * 4)
			local hi, lim = lo, math.min(n, off + span)
			while j < lim do
				local l = buffer.readi32(lineBuf, j * 4)
				if l < lo then
					lo = l
				elseif l > hi then
					hi = l
				end
				if hi - lo > 255 then
					break
				end
				j += 1
			end
			if off == 0 and j == n then
				baseline[1], single = lo, true
				break
			end
			if j < n and j - off < span then
				span = bit32.lshift(1, log2(j - off))
			end
			off += span
		end
	end
	local linegaplog2, baselineSize = log2(span), 1
	if not single then
		baselineSize = bit32.rshift(n - 1, linegaplog2) + 1
		for bi = 1, baselineSize do
			local st = (bi - 1) * span
			local lo = buffer.readi32(lineBuf, st * 4)
			for j = st + 1, math.min(n, st + span) - 1 do
				local lv = buffer.readi32(lineBuf, j * 4)
				if lv < lo then
					lo = lv
				end
			end
			baseline[bi] = lo
		end
	end
	local pos = writer.offset
	local buf = ensureBuf(writer, pos, 1 + n + baselineSize * 4)
	buffer.writeu8(buf, pos, bit32.band(linegaplog2, 0xff))
	local dataStart, lastOff = pos + 1, 0
	pos = dataStart
	if single then
		local base = baseline[1]
		if not self.hadUndoEmit and not self.hasLongJumps and self.minLine == self.maxLine then
			buffer.fill(buf, pos, 0, n)
			pos += n
		else
			for i = 0, n - 1 do
				local rel = bit32.band(buffer.readi32(lineBuf, i * 4) - base, 0xff)
				buffer.writeu8(buf, pos, bit32.band(rel - lastOff, 0xff))
				pos, lastOff = pos + 1, rel
			end
		end
		buffer.writei32(buf, pos, base)
		pos += 4
	else
		local startIdx, lastLine = 0, 0
		for bIdx = 1, baselineSize do
			local base, endIdx = baseline[bIdx], math.min(n, startIdx + span)
			for i = startIdx, endIdx - 1 do
				local rel = bit32.band(buffer.readi32(lineBuf, i * 4) - base, 0xff)
				buffer.writeu8(buf, pos, bit32.band(rel - lastOff, 0xff))
				pos, lastOff = pos + 1, rel
			end
			startIdx = endIdx
		end
		for i = 1, baselineSize do
			buffer.writei32(buf, pos, baseline[i] - lastLine)
			pos, lastLine = pos + 4, baseline[i]
		end
	end
	writer.offset = pos
	if baselineSize > 4096 then
		lineBaselineScratch = {}
	end
	return linegaplog2, dataStart, pos - dataStart
end
local function writeTypeInfoPayload(self: Self, writer: BufferWriter, raw: string, blobSize: number)
	local buf = ensureBuf(writer, writer.offset, blobSize)
	local pos, rawLen, uCount, tl = writer.offset, #raw, #self.tu, self.tl
	pos = wvi(buf, wvi(buf, wvi(buf, pos, rawLen), uCount), tl.count)
	buffer.writestring(buf, pos, raw)
	pos += rawLen
	for i = 1, uCount do
		buffer.writeu8(buf, pos, bit32.band(self.tu[i], 0xff))
		pos += 1
	end
	for i = 1, tl.count do
		buffer.writeu16(buf, pos, bit32.bor(bit32.band(tl.a[i], 0xff), bit32.lshift(bit32.band(tl.regs[i], 0xff), 8)))
		pos = wvi(buf, wvi(buf, pos + 2, tl.starts[i]), tl.ends[i] - tl.starts[i])
	end
	writer.offset = pos
end
local function calcTypeInfoSize(self: Self, raw: string): number
	local rawLen, uCount, tl = #raw, #self.tu, self.tl
	if rawLen == 0 and uCount == 0 and tl.count == 0 then
		return 0
	end
	local sz, tlS, tlE =
		varIntSize(rawLen) + varIntSize(uCount) + varIntSize(tl.count) + rawLen + uCount, tl.starts, tl.ends
	for i = 1, tl.count do
		assert(tlE[i] >= tlS[i], "endpc must be >= startpc")
		sz += 2 + varIntSize(tlS[i]) + varIntSize(tlE[i] - tlS[i])
	end
	return sz
end
local function writeFunction(self: Self, func: any, hasLines: boolean): (number?, number?, number)
	local writer = self.funcWriter :: BufferWriter
	local startOff = writer.offset
	local buf, cap = ensureBuf(writer, startOff, 10)
	local va = if func.isvararg then 0x01000000 else 0
	local h = bit32.bor(bit32.band(func.maxstacksize, 0xff), bit32.lshift(bit32.band(func.numparams, 0xff), 8))
	buffer.writeu32(buf, startOff, bit32.bor(h, bit32.lshift(bit32.band(func.nups, 0xff), 16), va))
	buffer.writeu8(buf, startOff + 4, bit32.band(func.flags, 0xff))
	writer.offset = startOff + 5
	local rawType: string, blobSize = func.typeinfo, calcTypeInfoSize(self, func.typeinfo)
	func.typeinfo = ""
	if blobSize > 0 then
		ensureBuf(writer, writer.offset, 5 + blobSize)
		local blobStart = wvi(writer.buf, writer.offset, blobSize)
		writer.offset = blobStart
		writeTypeInfoPayload(self, writer, rawType, blobSize)
		if self.retainProto or self.dumpFlags ~= 0 then
			func.typeinfo = buffer.readstring(writer.buf, blobStart, blobSize)
		end
	else
		buffer.writeu8(writer.buf, writer.offset, 0)
		writer.offset += 1
	end
	local insnCount = self.insnCount
	buf = ensureBuf(writer, writer.offset, 5 + insnCount * 4)
	local pos = wvi(buf, writer.offset, insnCount)
	if insnCount > 0 then
		local enc, bytes = self.encoder, insnCount * 4
		if enc == nil then
			buffer.copy(buf, pos, self.insnBuf, 0, bytes)
			pos += bytes
		else
			local okE = type(enc) == "function" or (type(enc) == "table" and type(enc.encode) == "function")
			assert(okE, "Invalid BytecodeEncoder: expected function or { encode = function }")
			local copy = table.create(insnCount) :: { number }
			for i = 0, insnCount - 1 do
				copy[i + 1] = buffer.readu32(self.insnBuf, i * 4)
			end
			local encoded = BC.applyCodeHook(copy, insnCount, enc, true)
			for i = 1, insnCount do
				buffer.writeu32(buf, pos, encoded[i])
				pos += 4
			end
		end
	end
	local constTypes, constVals, cCount = self.constTypes, self.constVals, #self.constTypes
	buf, cap = ensureBuf(writer, pos, 5 + cCount * 10)
	pos = wvi(buf, pos, cCount)
	for idx = 1, cCount do
		if pos + 36 > cap then
			buf, cap = ensureBuf(writer, pos, 36)
		end
		local ct, cv = constTypes[idx], constVals[idx]
		buffer.writeu8(buf, pos, ct)
		pos += 1
		if ct == C_STR or ct == C_CLOS then
			pos = wvi(buf, pos, cv :: number)
		elseif ct == C_NUM then
			buffer.writef64(buf, pos, cv :: number)
			pos += 8
		elseif ct == C_BOOL then
			buffer.writeu8(buf, pos, if cv then 1 else 0)
			pos += 1
		elseif ct == C_IMP then
			buffer.writeu32(buf, pos, cv :: number)
			pos += 4
		elseif ct == C_VEC or ct == C_VECD then
			local st, vec = if ct == C_VECD then 8 else 4, cv :: { number }
			local wf: (buffer, number, number) -> () = if st == 8 then buffer.writef64 else buffer.writef32
			for k = 0, 3 do
				wf(buf, pos + k * st, vec[k + 1])
			end
			pos += st * 4
		elseif ct == C_TBL or ct == C_TBLC then
			local withC, sh = ct == C_TBLC, self.tableShapes[(cv :: number) + 1]
			local len, keys, consts = sh.length, sh.keys, sh.constants
			buf, cap = ensureBuf(writer, pos, 5 + len * (if withC then 9 else 5))
			pos = wvi(buf, pos, len)
			for i = 1, len do
				pos = wvi(buf, pos, keys[i])
				if withC then
					buffer.writei32(buf, pos, consts[i])
					pos += 4
				end
			end
		elseif ct == C_CLS then
			local sh = self.classShapes[(cv :: number) + 1]
			local props, methods = sh.propertyNames, sh.methodNames
			local nPI, nPS = sh.numPrivateInstanceProps or 0, sh.numPrivateStaticProps or 0
			buf, cap = ensureBuf(writer, pos, 17 + (#props + #methods) * 5)
			pos = wvi(buf, pos, sh.className)
			buffer.writeu16(buf, pos, bit32.bor(bit32.band(nPI, 0xff), bit32.lshift(bit32.band(nPS, 0xff), 8)))
			pos = wvi(buf, wvi(buf, pos + 2, #props + nPI), #methods + nPS)
			for _, list in { props, methods } do
				for i = 1, #list do
					pos = wvi(buf, pos, list[i])
				end
			end
		end
	end
	local protos = self.protos
	buf = ensureBuf(writer, pos, 18 + #protos * 5)
	pos = wvi(buf, pos, #protos)
	for i = 1, #protos do
		pos = wvi(buf, pos, protos[i])
	end
	pos = wvi(buf, wvi(buf, pos, func.linedefined), func.debugname)
	local gap: number?, lineStart: number?, lineLen = nil, nil, 0
	buffer.writeu8(buf, pos, if hasLines then 1 else 0)
	writer.offset = pos + 1
	if hasLines then
		gap, lineStart, lineLen = writeLineInfo(self, writer)
	end
	local dl, du = self.dl, self.du
	local hasDbg = dl.count > 0 or #du > 0
	buf = ensureBuf(writer, writer.offset, if hasDbg then 12 + dl.count * 16 + #du * 5 else 1)
	pos = writer.offset
	buffer.writeu8(buf, pos, if hasDbg then 1 else 0)
	pos += 1
	if hasDbg then
		pos = wvi(buf, pos, dl.count)
		for i = 1, dl.count do
			pos = wvi(buf, wvi(buf, wvi(buf, pos, dl.a[i]), dl.starts[i]), dl.ends[i])
			buffer.writeu8(buf, pos, bit32.band(dl.regs[i], 0xff))
			pos += 1
		end
		pos = wvi(buf, pos, #du)
		for i = 1, #du do
			pos = wvi(buf, pos, du[i])
		end
	end
	local fbN, inlinable = #self.fbKinds, bit32.btest(func.flags, ProtoFlags.LPF_INLINABLE)
	buf = ensureBuf(writer, pos, 15 + fbN * 6 + if inlinable then 10 else 0)
	pos = wvi(buf, pos, fbN)
	for i = 1, fbN do
		buffer.writeu8(buf, pos, self.fbKinds[i])
		pos = wvi(buf, pos + 1, self.fbData[i])
	end
	if inlinable then
		pos = wvi64(buf, pos, func.costModelLo, func.costModelHi)
	end
	writer.offset = pos
	self.funcOffsets[self.currentFunction + 1], self.funcLens[self.currentFunction + 1] = startOff, pos - startOff
	return gap, lineStart, lineLen
end
local function captureProto(self: Self, fid: number, f: any, hasL: boolean, cGap: number?, cOff: number?, cLen: number)
	local n, insnBuf = self.insnCount, self.insnBuf
	local insns: { number }
	if n == 0 then
		insns = EMPTY_FROZEN_ARR
	else
		insns = table.create(n) :: { number }
		for i = 0, n - 1 do
			insns[i + 1] = buffer.readu32(insnBuf, i * 4)
		end
		table.freeze(insns)
	end
	local p = if #self.protos == 0 then EMPTY_FROZEN_ARR else table.freeze(table.clone(self.protos))
	local lineData: string?, linegap: number? = nil, nil
	if hasL and n > 0 then
		if cGap ~= nil and cOff ~= nil then
			linegap, lineData = cGap, buffer.readstring((self.funcWriter :: BufferWriter).buf, cOff, cLen)
		else
			local w = lineScratch or newWriter(512)
			w.offset = 0
			local g, ds, dl = writeLineInfo(self, w)
			linegap, lineData, w.offset = g, buffer.readstring(w.buf, ds, dl), 0
			lineScratch = if w.cap <= 65536 then w else nil
		end
	end
	local strList, dl, du = self.stringList, self.dl, self.du
	local dlCount, duCount = dl.count, #du
	local locvars: any, upvalues: { string? }? = nil, nil
	if dlCount > 0 or duCount > 0 then
		if dlCount == 0 then
			locvars = EMPTY_FROZEN_ARR
		else
			local lvars: { any } = table.create(dlCount)
			local dlA, dlRegs, dlStarts, dlEnds = dl.a, dl.regs, dl.starts, dl.ends
			for j = 1, dlCount do
				local vn, r = if dlA[j] == 0 then nil else strList[dlA[j]], bit32.band(dlRegs[j], 0xff)
				lvars[j] = table.freeze({ varname = vn, startpc = dlStarts[j], endpc = dlEnds[j], reg = r })
			end
			locvars = table.freeze(lvars)
		end
		if duCount > 0 then
			local uvals = table.create(duCount) :: { string? }
			for j = 1, duCount do
				uvals[j] = if du[j] == 0 then nil else strList[du[j]]
			end
			upvalues = table.freeze(uvals)
		elseif bit32.band(f.nups, 0xff) == 0 then
			upvalues = EMPTY_FROZEN_ARR
		end
	end
	local cTypes, cVals = self.constTypes, self.constVals
	local cCount = #cTypes
	local kTypes: { number }, kValues: { any }
	if cCount == 0 then
		kTypes, kValues = EMPTY_FROZEN_ARR, EMPTY_FROZEN_ARR
	else
		kTypes, kValues = table.clone(cTypes), table.create(cCount)
		for j = 1, cCount do
			local ct, cv = cTypes[j], cVals[j]
			if ct == C_BOOL or ct == C_NUM or ct == C_CLOS then
				kValues[j] = cv
			elseif ct == C_VEC or ct == C_VECD then
				kValues[j] = table.freeze(cv :: { number })
			elseif ct == C_STR then
				kValues[j] = if (cv :: number) == 0 then "" else (strList[cv :: number] or "")
			elseif ct == C_IMP then
				kValues[j] = bit32.bor(cv :: number, 0)
			elseif ct == C_TBL or ct == C_TBLC then
				local sh = self.tableShapes[(cv :: number) + 1]
				local cs = if ct == C_TBLC then table.freeze(sh.constants) else nil
				kValues[j] = table.freeze({ keys = table.freeze(sh.keys), constants = cs, length = sh.length })
			elseif ct == C_CLS then
				local sh = self.classShapes[(cv :: number) + 1]
				table.freeze(sh.propertyNames)
				table.freeze(sh.methodNames)
				kValues[j] = table.freeze(sh)
			end
		end
		table.freeze(kTypes)
		table.freeze(kValues)
	end
	local fbN, fbKinds, fbData = #self.fbKinds, self.fbKinds, self.fbData
	local feedback: any = nil
	if fbN > 0 then
		local fb: { any } = table.create(fbN)
		for j = 1, fbN do
			fb[j] = table.freeze({ kind = fbKinds[j], data = bit32.bor(fbData[j], 0) })
		end
		feedback = table.freeze(fb)
	end
	local flags = bit32.band(f.flags, 0xff)
	local inlinable = bit32.btest(flags, ProtoFlags.LPF_INLINABLE)
	local costModelLo = if inlinable then bit32.bor(f.costModelLo, 0) else nil
	local costModelHi = if inlinable then bit32.bor(f.costModelHi, 0) else nil
	local captured = assert(self.capturedProtos, "capturedProtos not initialized")
	captured[fid + 1] = table.freeze({
		id = fid,
		maxstacksize = bit32.band(f.maxstacksize, 0xff),
		numparams = bit32.band(f.numparams, 0xff),
		nups = bit32.band(f.nups, 0xff),
		isvararg = f.isvararg == true,
		flags = flags,
		code = insns,
		kTypes = kTypes,
		kValues = kValues,
		p = p,
		linedefined = f.linedefined,
		debugname = if f.debugname == 0 then nil else strList[f.debugname],
		lineData = lineData,
		linegaplog2 = linegap,
		locvars = locvars,
		upvalues = upvalues,
		typeinfo = if #(f.typeinfo :: string) > 0 then f.typeinfo else nil,
		feedback = feedback,
		costModelLo = costModelLo,
		costModelHi = costModelHi,
	}) :: any
end
local function checkHasLines(self: Self): boolean
	if self.noDebugLines or self.insnCount == 0 or (self.hasZeroLine and not self.hadUndoEmit) then
		return false
	elseif not self.hasZeroLine then
		return true
	end
	for i = 0, self.insnCount - 1 do
		if buffer.readi32(self.lineBuf, i * 4) == 0 then
			return false
		end
	end
	return true
end
function M.endFunction(self: Self, maxStack: number, nups: number, flags: number?, costLo: number?, costHi: number?)
	assert(self.currentFunction >= 0, "not inside a function")
	local f, rawTi = self.functions[self.currentFunction + 1], self.functionTypeInfo
	f.maxstacksize, f.nups, f.flags, f.costModelLo, f.costModelHi, f.typeinfo, self.functionTypeInfo =
		maxStack, nups, flags or 0, costLo or 0, costHi or 0, rawTi, ""
	if self.dumpFlags ~= 0 then
		f.dump = getDis().dumpCurrentFunction(self)
	end
	local hasLines, cGap: number?, cLineStart: number?, cLineLen = checkHasLines(self), nil, nil, 0
	if self.serializeBytes then
		cGap, cLineStart, cLineLen = writeFunction(self, f, hasLines)
	else
		f.typeinfo = ""
		if self.retainProto or self.dumpFlags ~= 0 then
			local sz = calcTypeInfoSize(self, rawTi)
			if sz > 0 then
				local w = typeInfoScratch or newWriter(math.max(256, sz))
				w.offset = 0
				writeTypeInfoPayload(self, w, rawTi, sz)
				f.typeinfo, w.offset = buffer.readstring(w.buf, 0, w.offset), 0
				typeInfoScratch = if w.cap <= 65536 then w else nil
			end
		end
	end
	if self.retainProto then
		captureProto(self, self.currentFunction, f, hasLines, cGap, cLineStart, cLineLen)
	end
	self.totalEmittedInsns += self.insnCount
	clearFuncState(self)
	updateInsnLimit(self)
end
function M.getVersion(self: Self): number
	return if self.flags.DebugLuauUserDefinedClasses then T.LBC_VERSION_CLASSES else T.LBC_VERSION_TARGET
end
function M.finalize(self: Self)
	assert(not self.finalized and self.currentFunction == -1, "invalid finalize state")
	assert(self.mainFunction >= 0 and self.mainFunction < #self.functions, "invalid finalize state")
	self.finalized = true
	local ud: any = nil
	if #self.userdataTypes > 0 then
		local udIdx: { number }, udNames: { number } = {}, {}
		for i, u in self.userdataTypes do
			if u.used and u.nameRef == 0 then
				u.nameRef = addStringTableEntry(self, u.name)
			end
			if u.nameRef ~= 0 then
				udIdx[#udIdx + 1], udNames[#udNames + 1] = i, u.nameRef
			end
		end
		if #udIdx > 0 then
			ud = { udIdx, udNames }
		end
	end
	if not self.serializeBytes then
		return
	end
	local hdr = self._hdr
	hdr[1], hdr[2], hdr[3], hdr[4] = M.getVersion(self), T.LBC_TYPE_VERSION_TARGET, #self.functions, self.mainFunction
	local fw = self.funcWriter :: BufferWriter
	self.bytecode = BC.packModuleBytes(hdr, self.stringList, fw.buf, self.funcOffsets, self.funcLens, ud)
end
function M.getBytecode(self: Self): string
	assert(self.finalized and self.serializeBytes and #self.bytecode > 0, "bytecode is not finalized")
	return self.bytecode
end
local function checkImportSlot(v: unknown, argIdx: number): number
	if type(v) ~= "number" then
		CallerError.throw(
			"bad argument #" .. tostring(argIdx) .. " to 'getImportId' (number expected, got " .. type(v) .. ")",
			2
		)
	end
	local n = v :: number
	if n < 0 or n > 1023 or n ~= math.floor(n) then
		CallerError.throw(
			"bad argument #" .. tostring(argIdx) .. " to 'getImportId' (import id out of range 0..1023)",
			2
		)
	end
	return n
end
function M.getStringHash(str: string): number
	if type(str) ~= "string" then
		CallerError.throw("bad argument #1 to 'getStringHash' (string expected, got " .. type(str) .. ")", 2)
	end
	local cached = stringHashCache[str]
	if cached ~= nil then
		return cached
	end
	local len, h = #str, #str
	for i = len, 1, -1 do
		h = bit32.bxor(h, (bit32.lshift(h, 5) + bit32.rshift(h, 2) + string.byte(str, i)) % 0x100000000)
	end
	if len <= 64 then
		if stringHashCacheCount >= 8192 then
			table.clear(stringHashCache)
			stringHashCacheCount = 0
		end
		stringHashCache[str], stringHashCacheCount = h, stringHashCacheCount + 1
	end
	return h
end
function M.getImportId(id0: number, id1: number?, id2: number?): number
	local b0 = checkImportSlot(id0, 1)
	if id1 == nil then
		if id2 ~= nil then
			CallerError.throw("bad argument #2 to 'getImportId' (cannot specify id2 without id1)", 2)
		end
		return bit32.bor(bit32.lshift(1, 30), bit32.lshift(b0, 20))
	end
	local b1 = checkImportSlot(id1, 2)
	if id2 == nil then
		return bit32.bor(bit32.lshift(2, 30), bit32.lshift(b0, 20), bit32.lshift(b1, 10))
	end
	local b2 = checkImportSlot(id2, 3)
	return bit32.bor(bit32.lshift(3, 30), bit32.lshift(b0, 20), bit32.lshift(b1, 10), b2)
end
function M.setDumpFlags(self: Self, flags: number)
	self.dumpFlags = flags
end
function M.setDumpSource(self: Self, source: string)
	self.dumpSourceLines = getDis().splitDumpSourceLines(source)
end
function M.dumpCurrentFunction(self: Self): string
	return if self.currentFunction < 0 then "" else getDis().dumpCurrentFunction(self)
end
function M.dumpFunction(self: Self, fid: number): string
	assert(fid >= 0 and fid < #self.functions, "invalid function id")
	return self.functions[fid + 1].dump
end
function M.dumpEverything(self: Self): string
	local parts = table.create(#self.functions) :: { string }
	for i = 1, #self.functions do
		parts[i] = self.functions[i].dump
	end
	return table.concat(parts)
end
function M.dumpSourceRemarks(self: Self): string
	return getDis().dumpSourceRemarks(self)
end
function M.dumpTypeInfo(self: Self): string
	return getDis().dumpTypeInfo(self)
end
function M.toProtoModule(self: Self): Types.ProtoModule
	if not self.retainProto then
		assert(self.encoder == nil, "toProtoModule requires retainProto = true when an encoder is configured")
		assert(self.finalized and self.serializeBytes and #self.bytecode > 0, "bytecode is not finalized")
		local mod, err = BC.deserialize(self.bytecode)
		return assert(mod, err)
	end
	assert(self.finalized, "bytecode is not finalized")
	if self.resolvedProtoModule ~= nil then
		return self.resolvedProtoModule
	end
	local strList, udList: { string }? = self.stringList, nil
	if #self.userdataTypes > 0 then
		local u: { string } = {}
		for idx, ud in self.userdataTypes do
			if ud.nameRef ~= 0 then
				u[idx] = strList[ud.nameRef] or ""
			end
		end
		if next(u) ~= nil then
			udList = table.freeze(u)
		end
	end
	local capturedProtos = assert(self.capturedProtos, "capturedProtos not initialized")
	local mod: any = {
		version = M.getVersion(self),
		typesversion = T.LBC_TYPE_VERSION_TARGET,
		strings = if #strList == 0 then EMPTY_FROZEN_ARR else table.freeze(table.clone(strList)),
		protos = table.freeze(capturedProtos),
		mainid = self.mainFunction,
		userdataTypes = udList,
	}
	self.resolvedProtoModule = table.freeze(mod)
	return mod
end
return table.freeze(M)
