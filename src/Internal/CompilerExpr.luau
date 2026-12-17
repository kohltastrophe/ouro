--!strict
--!optimize 2
--!native
-- Luau 0.750 expression, table, fastcall, closure, and lvalue compiler (CompileSyntax flat-vector edition).
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local BytecodeBuilder = require("./BytecodeBuilder")
local BytecodeDefs = require("./BytecodeDefs")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerFolding = require("./CompilerFolding")
local CompileSyntax = require("./CompileSyntax")

local OP, Builtins, Types, Captures =
	BytecodeDefs.Opcodes, BytecodeDefs.Builtins, BytecodeDefs.Types, BytecodeDefs.Captures
local CT, GlobalState = CompilerBuiltins.ConstantType, CompilerBuiltins.GlobalState
const kInvalidReg = 255
const kInvalidUpvalue = -1
const kMaxUpvalueCount = 200
local EMPTY_SHAPE: CompilerFolding.TableShapePrediction = { arraySize = 0, hashSize = 0 }
local FORMAT_HASH = BytecodeBuilder.getStringHash("format")
local bcbEmitABC, bcbEmitABCAux, bcbEmitAD, bcbEmitAux =
	BytecodeBuilder.emitABC, BytecodeBuilder.emitABCAux, BytecodeBuilder.emitAD, BytecodeBuilder.emitAux
local bcbEmitLabel, bcbUndoEmit = BytecodeBuilder.emitLabel, BytecodeBuilder.undoEmit
local bcbAddConstStr, bcbAddConstNum = BytecodeBuilder.addConstantString, BytecodeBuilder.addConstantNumber
local TY_NUM, TY_VEC, TY_TBL = Types.LBC_TYPE_NUMBER, Types.LBC_TYPE_VECTOR, Types.LBC_TYPE_TABLE
const CT_Unk = 0
const LV_LOC = 1
const LV_UPV = 2
const LV_GLB = 3
const LV_IDXN = 4
const LV_IDXNUM = 5
const LV_IDXE = 6
const LV_PRIV = 7

-- CompileSyntax node kind constants (for constant folding)
const ExprGroup = 1
const ExprConstantNil = 2
const ExprConstantBool = 3
const ExprConstantNumber = 4
const ExprConstantString = 5
const ExprLocal = 6
const ExprGlobal = 7
const ExprVarargs = 8
const ExprCall = 9
const ExprMethodCall = 10
const ExprTableCall = 11
const ExprIndexName = 12
const ExprIndexExpr = 13
const ExprFunction = 14
const ExprTable = 15
const ExprTypeAssertion = 16
const ExprIfElse = 17
const ExprInterpString = 18
const ExprInstantiate = 19
const ExprUnaryNot = 20
const ExprUnaryMinus = 21
const ExprUnaryLen = 22
const ExprBinaryAdd = 23
const ExprBinarySub = 24
const ExprBinaryMul = 25
const ExprBinaryDiv = 26
const ExprBinaryFloorDiv = 27
const ExprBinaryMod = 28
const ExprBinaryPow = 29
const ExprBinaryConcat = 30
const ExprBinaryCompareNe = 31
const ExprBinaryCompareEq = 32
const ExprBinaryCompareLt = 33
const ExprBinaryCompareLe = 34
const ExprBinaryCompareGt = 35
const ExprBinaryCompareGe = 36
const ExprBinaryAnd = 37
const ExprBinaryOr = 38

local UNARY_OPS: { [number]: number } = table.freeze({
	[ExprUnaryNot] = OP.LOP_NOT,
	[ExprUnaryMinus] = OP.LOP_MINUS,
	[ExprUnaryLen] = OP.LOP_LENGTH,
})
local JUMPXEQK_OP: { [number]: number } = table.freeze({
	[CT.Nil] = OP.LOP_JUMPXEQKNIL,
	[CT.Boolean] = OP.LOP_JUMPXEQKB,
	[CT.Number] = OP.LOP_JUMPXEQKN,
	[CT.String] = OP.LOP_JUMPXEQKS,
})
local BIN_ARITH: { [number]: number } = table.freeze({
	[ExprBinaryAdd] = OP.LOP_ADD,
	[ExprBinarySub] = OP.LOP_SUB,
	[ExprBinaryMul] = OP.LOP_MUL,
	[ExprBinaryDiv] = OP.LOP_DIV,
	[ExprBinaryFloorDiv] = OP.LOP_IDIV,
	[ExprBinaryMod] = OP.LOP_MOD,
	[ExprBinaryPow] = OP.LOP_POW,
})
local BIN_ARITHK: { [number]: number } = table.freeze({
	[ExprBinaryAdd] = OP.LOP_ADDK,
	[ExprBinarySub] = OP.LOP_SUBK,
	[ExprBinaryMul] = OP.LOP_MULK,
	[ExprBinaryDiv] = OP.LOP_DIVK,
	[ExprBinaryFloorDiv] = OP.LOP_IDIVK,
	[ExprBinaryMod] = OP.LOP_MODK,
	[ExprBinaryPow] = OP.LOP_POWK,
})
local JUMP_CMP_POS: { [number]: number } = table.freeze({
	[ExprBinaryCompareNe] = OP.LOP_JUMPIFNOTEQ,
	[ExprBinaryCompareEq] = OP.LOP_JUMPIFEQ,
	[ExprBinaryCompareLt] = OP.LOP_JUMPIFLT,
	[ExprBinaryCompareGt] = OP.LOP_JUMPIFLT,
	[ExprBinaryCompareLe] = OP.LOP_JUMPIFLE,
	[ExprBinaryCompareGe] = OP.LOP_JUMPIFLE,
})
local JUMP_CMP_NEG: { [number]: number } = table.freeze({
	[ExprBinaryCompareNe] = OP.LOP_JUMPIFEQ,
	[ExprBinaryCompareEq] = OP.LOP_JUMPIFNOTEQ,
	[ExprBinaryCompareLt] = OP.LOP_JUMPIFNOTLT,
	[ExprBinaryCompareGt] = OP.LOP_JUMPIFNOTLT,
	[ExprBinaryCompareLe] = OP.LOP_JUMPIFNOTLE,
	[ExprBinaryCompareGe] = OP.LOP_JUMPIFNOTLE,
})

export type CompilerCtx = any
type Ctx = CompilerCtx
local D: any = nil
local allocReg: (Ctx, number, number) -> number
local getConstantIndex: (Ctx, number, number?, any?) -> number
local emitLoadK: (Ctx, number, number) -> ()
local setDebugLineOffset: (Ctx, number) -> ()
local patchJump: (Ctx, number, number, number) -> ()

local cNodes: { vector }, cLocs: { vector }, cLists: { number }
local cStrings: { string }, cNumbers: { number }, cBc: any
local cCT: { [number]: number }, cCV: { [number]: any }, cLA: { [number]: boolean }, cLR: { [number]: number }
local cLName: { number }, cLDepth: { number }, cLLoopDepth: { number }, cLFlags: { number }
local cFuncRecs: { CompileSyntax.FunctionRecord }, cExprT: { [number]: number }

local function setActiveCtx(ctx: Ctx?)
	if ctx ~= nil then
		cNodes, cLocs, cLists = ctx.nodes, ctx.locs, ctx.lists
		cStrings, cNumbers, cBc = ctx.strings, ctx.numbers, ctx.bytecode
		cCT, cCV, cLA, cLR = ctx.constTypes, ctx.constVals, ctx.localAllocated, ctx.localReg
		cLName, cLDepth, cLLoopDepth, cLFlags = ctx.localName, ctx.localDepth, ctx.localLoopDepth, ctx.localFlags
		cFuncRecs, cExprT = ctx.funcRecs, ctx.exprTypes
	else
		local n: any = nil
		cNodes, cLocs, cLists, cStrings, cNumbers, cBc = n, n, n, n, n, n
		cCT, cCV, cLA, cLR, cLName, cLDepth, cLLoopDepth, cLFlags, cFuncRecs, cExprT = n, n, n, n, n, n, n, n, n, n
	end
end

local function bind(deps: any)
	D = deps
	allocReg, getConstantIndex, emitLoadK = deps.allocReg, deps.getConstantIndex, deps.emitLoadK
	setDebugLineOffset, patchJump = deps.setDebugLineOffset, deps.patchJump
end

local function emitABCAux(op: number, a: number, b: number, c: number, aux: number)
	bcbEmitABCAux(cBc, op, a, b, c, aux)
end
local function emitJump(op: number, a: number): number
	local l = bcbEmitLabel(cBc)
	bcbEmitAD(cBc, op, a, 0)
	return l
end
local function emitNil(reg: number, count: number)
	for i = 0, count - 1 do
		bcbEmitABC(cBc, OP.LOP_LOADNIL, reg + i, 0, 0)
	end
end
local function remark(ctx: Ctx, fmt: string, ...: any)
	if ctx.needsRemarks then
		cBc:addDebugRemark(if select("#", ...) > 0 then string.format(fmt, ...) else fmt)
	end
end
local function isConstant(id: number): boolean
	local ct = cCT[id]
	return ct ~= nil and ct ~= CT_Unk
end
local function checkConst(ctx: Ctx, cid: number, nodeId: number)
	if cid < 0 then
		D.checkConstantNode(ctx, cid, nodeId)
	end
end
local function getConstNum(ctx: Ctx, id: number): number
	if cCT[id] == CT.Number then
		local cid = bcbAddConstNum(cBc, cCV[id] :: number)
		checkConst(ctx, cid, id)
		return cid
	end
	return -1
end
local function fastLocReg(ctx: Ctx, id: number): number
	local d = cNodes[id]
	local k = d.x
	if k == ExprLocal then
		local lid = d.y
		return if cLA[lid] then cLR[lid] else -1
	end
	return if k == ExprGroup or k == ExprTypeAssertion then D.getExprLocalReg(ctx, id) else -1
end
local function fastDbgOff(ctx: Ctx, off: number)
	if ctx.debugLevel >= 1 then
		if off >= ctx.lastLineStart and off < ctx.lastLineEnd then
			cBc.debugLine = ctx.lastLineNum
		else
			setDebugLineOffset(ctx, off)
		end
	end
end
local function fastDbgNode(ctx: Ctx, id: number)
	if ctx.debugLevel >= 1 and id ~= 0 then
		cBc.debugLine = cLocs[id].z + 1
	end
end
local function addConstSym(ctx: Ctx, symId: number): (number, number)
	local strRef, h = ctx.symbolStrRefs[symId], ctx.symbolHashes[symId]
	if strRef == nil or h == nil then
		local name = cStrings[symId]
		strRef = strRef or cBc:addStringTableEntry(name)
		h = h or BytecodeBuilder.getStringHash(name)
		ctx.symbolStrRefs[symId], ctx.symbolHashes[symId] = strRef, h
	end
	return cBc:addConstantStringRef(strRef), h
end
local function tryEmitImport(_ctx: Ctx, target: number, id0: number, id1: number?, id2: number?): boolean
	if id0 < 1024 and (id1 == nil or id1 < 1024) and (id2 == nil or id2 < 1024) then
		local iid = BytecodeBuilder.getImportId(id0, id1, id2)
		local cid = cBc:addImport(iid)
		if cid >= 0 and cid < 32768 then
			bcbEmitAD(cBc, OP.LOP_GETIMPORT, target, cid)
			bcbEmitAux(cBc, iid)
			return true
		end
	end
	return false
end
local function hintTempType(ctx: Ctx, id: number, reg: number, expTy: number, instLen: number)
	local ty = cExprT[id]
	if ty ~= nil and ty ~= expTy then
		D.hintTemporaryExprRegType(ctx, id, reg, expTy, instLen)
	end
end
local function encodeHashSize(hashSize: number): number
	if hashSize == 0 then
		return 0
	end
	local log2 = 0
	while bit32.lshift(1, log2) < hashSize do
		log2 += 1
	end
	return log2 + 1
end
local function finishCall(target: number, regs: number, cnt: number, isTop: boolean)
	if not isTop then
		for i = 0, cnt - 1 do
			bcbEmitABC(cBc, OP.LOP_MOVE, target + i, regs + i, 0)
		end
	end
end

local compileExpr: (Ctx, number, number, boolean?) -> ()
local compileExprAutoTemp: (Ctx, number, number, number?) -> number
local compileExprAuto: (Ctx, number) -> number
local compileExprTempMultRet: (Ctx, number, number) -> boolean
local compileExprTempTop: (Ctx, number, number) -> ()
local compileExprVarargs: (Ctx, number, number, number, boolean?) -> ()
local compileExprCall: (Ctx, number, number, number, boolean?, boolean?) -> ()
local compileExprFunction: (Ctx, number, number, number?) -> ()
local compileExprTable: (Ctx, number, number, boolean, number) -> ()
local compileLValueIndexUnboxed: (Ctx, number, number) -> (number, number, number, any, number, number)
local compileLValueUnboxed: (Ctx, number) -> (number, number, number, any, number, number)
local compileLValueUseUnboxed: (Ctx, number, number, number, any, number, number, number, boolean, number) -> ()

local function tryIndexConstantTable(ctx: Ctx, exprId: number): number
	local d = cNodes[exprId]
	local tblLocId = CompilerFolding.unwrapExprOfType(ctx.tree, d.y, ExprLocal)
	if tblLocId == 0 then
		return 0
	end
	local lid, vars = cNodes[tblLocId].y, ctx.vars
	local initId = vars.init[lid]
	if vars.owner[lid] == nil or vars.written[lid] or initId == 0 or ctx.tableConstants[lid] ~= 1 then
		return 0
	end
	local tblId = CompilerFolding.unwrapExprOfType(ctx.tree, initId, ExprTable)
	if tblId == 0 then
		return 0
	end
	local itemsL = cNodes[tblId].y
	local cnt = cLists[itemsL]
	if cnt == 0 then
		return 0
	end
	local fmap = ctx.constTableFieldCache[tblId]
	if fmap == nil then
		fmap = {}
		for i = 0, cnt - 1 do
			local base = itemsL + i * 3
			local ik = cLists[base + 1]
			if ik == 1 or ik == 2 then -- Record or General
				local keyId = cLists[base + 2]
				local kt = cCT[keyId]
				if kt == nil or kt == CT_Unk then
					table.clear(fmap)
				elseif kt == CT.String and #((cCV[keyId] :: string?) or "") ~= 0 then
					fmap[cCV[keyId] :: string] = cLists[base + 3]
				end
			end
		end
		ctx.constTableFieldCache[tblId] = fmap
	end
	return fmap[cStrings[d.z]] or 0
end

local function getFunctionExpr(ctx: Ctx, id: number): number
	local v, cur = ctx.vars, id
	while true do
		local d = cNodes[cur]
		local k = d.x
		if k == ExprLocal then
			local lid = d.y
			if v.owner[lid] ~= nil and not v.written[lid] and v.init[lid] ~= 0 then
				cur = v.init[lid]
				continue
			end
			return 0
		elseif k == ExprIndexName then
			local vid = if not ctx.flagDebugClasses or not bit32.btest(cNodes[cur + 1].z, 1)
				then tryIndexConstantTable(ctx, cur)
				else 0
			if vid ~= 0 then
				cur = vid
				continue
			end
			return 0
		elseif k == ExprGroup or k == ExprTypeAssertion or k == ExprInstantiate then
			cur = d.y
			continue
		end
		return if k == ExprFunction then cur else 0
	end
end

local function isExprMultRet(ctx: Ctx, id: number): boolean
	local d = cNodes[id]
	local k = d.x
	if k ~= ExprCall and k ~= ExprMethodCall and k ~= ExprTableCall then
		return k == ExprVarargs
	elseif ctx.optimizationLevel <= 1 then
		return true
	elseif isConstant(id) then
		return false
	end
	local bfid = ctx.builtins[id]
	if bfid and bfid ~= 0 then
		return CompilerBuiltins.getBuiltinInfo(bfid).results ~= 1
	end
	local fid = getFunctionExpr(ctx, d.y)
	return not (fid ~= 0 and ctx.functions[fid] and ctx.functions[fid].returnsOne)
end

local function compileCompareJump(ctx: Ctx, exprId: number, not_: boolean?): number
	local isNot, oldTop, d = not_ == true, ctx.regTop, cNodes[exprId]
	local k, leftId, rightId = d.x, d.y, d.z
	local isEq, opConst = k == ExprBinaryCompareEq or k == ExprBinaryCompareNe, isConstant(rightId)
	if isEq and not opConst and isConstant(leftId) then
		opConst, leftId, rightId = true, rightId, leftId
	end
	if opConst and (cCT[rightId] == CT.Vectorf or cCT[rightId] == CT.Vectord) then
		opConst = false
	end
	local rl = compileExprAuto(ctx, leftId)
	if isEq and opConst then
		local ct = cCT[rightId]
		local opc = JUMPXEQK_OP[ct] or error("Unexpected constant type")
		local cid = if ct == CT.Nil
			then 0
			elseif ct == CT.Boolean then (if cCV[rightId] then 1 else 0)
			else getConstantIndex(ctx, rightId)
		checkConst(ctx, cid, exprId)
		local jl = emitJump(opc, rl)
		bcbEmitAux(cBc, bit32.bor(cid, if (k == ExprBinaryCompareEq) == isNot then 0x80000000 else 0))
		ctx.regTop = oldTop
		return jl
	end
	local rr, swap = compileExprAuto(ctx, rightId), k == ExprBinaryCompareGt or k == ExprBinaryCompareGe
	local jl = emitJump((if isNot then JUMP_CMP_NEG else JUMP_CMP_POS)[k] or OP.LOP_NOP, if swap then rr else rl)
	bcbEmitAux(cBc, if swap then rl else rr)
	ctx.regTop = oldTop
	return jl
end

local function compileConditionValue(ctx: Ctx, id: number, target: number?, skipJump: { number }, onlyTruth: boolean)
	local ct = cCT[id]
	if ct ~= nil and ct ~= CT_Unk then
		if CompilerFolding.isTruthfulVal(ct, cCV[id]) == onlyTruth then
			if target ~= nil then
				compileExpr(ctx, id, target, true)
			end
			skipJump[#skipJump + 1] = emitJump(OP.LOP_JUMP, 0)
		end
		return
	end
	local d = cNodes[id]
	local k = d.x
	if k == ExprBinaryAnd or k == ExprBinaryOr then
		if onlyTruth == (k == ExprBinaryAnd) then
			local ej = D.popPool(ctx.jumpListPool)
			compileConditionValue(ctx, d.y, nil, ej, not onlyTruth)
			compileConditionValue(ctx, d.z, target, skipJump, onlyTruth)
			D.patchJumps(ctx, id, ej, bcbEmitLabel(cBc))
			D.pushPool(ctx.jumpListPool, ej)
		else
			compileConditionValue(ctx, d.y, target, skipJump, onlyTruth)
			compileConditionValue(ctx, d.z, target, skipJump, onlyTruth)
		end
		return
	elseif k >= ExprBinaryCompareNe and k <= ExprBinaryCompareGe then
		if target ~= nil then
			bcbEmitABC(cBc, OP.LOP_LOADB, target, if onlyTruth then 1 else 0, 0)
		end
		skipJump[#skipJump + 1] = compileCompareJump(ctx, id, not onlyTruth)
		return
	elseif (k == ExprUnaryNot and target == nil) or k == ExprGroup then
		compileConditionValue(ctx, d.y, target, skipJump, if k == ExprGroup then onlyTruth else not onlyTruth)
		return
	end
	local oldTop, reg = ctx.regTop, target or 0
	if target ~= nil then
		compileExpr(ctx, id, reg, true)
	else
		reg = compileExprAuto(ctx, id)
	end
	skipJump[#skipJump + 1] = emitJump(if onlyTruth then OP.LOP_JUMPIF else OP.LOP_JUMPIFNOT, reg)
	ctx.regTop = oldTop
end

local function isConditionFast(id: number): boolean
	if isConstant(id) then
		return true
	end
	local d = cNodes[id]
	local k = d.x
	if k >= ExprBinaryCompareNe and k <= ExprBinaryOr then
		return true
	end
	return k == ExprGroup and isConditionFast(d.y)
end

local function unrollConcats(_ctx: Ctx, args: { number })
	while true do
		local n = #args
		local back = args[n]
		local d = cNodes[back]
		if d.x ~= ExprBinaryConcat then
			break
		end
		args[n], args[n + 1] = d.y, d.z
	end
end

local function compileExprBinary(ctx: Ctx, eid: number, target: number, tt: boolean)
	local oldTop, d = ctx.regTop, cNodes[eid]
	local k, leftId, rightId = d.x, d.y, d.z
	if k <= ExprBinaryPow then
		local arithK = BIN_ARITHK[k]
		local rc = getConstNum(ctx, rightId)
		if rc >= 0 and rc <= 255 then
			local rl = compileExprAuto(ctx, leftId)
			bcbEmitABC(cBc, arithK, target, rl, rc)
			hintTempType(ctx, leftId, rl, TY_NUM, 1)
		else
			local ty, isSD = cExprT[eid], k == ExprBinarySub or k == ExprBinaryDiv
			local isComm = ctx.optimizationLevel >= 2
				and (k == ExprBinaryAdd or k == ExprBinaryMul)
				and (ty == TY_NUM or (ty == TY_VEC and k == ExprBinaryMul))
			local lc = if isSD or isComm then getConstNum(ctx, leftId) else -1
			if lc >= 0 and lc <= 255 then
				local rr = compileExprAuto(ctx, rightId)
				local kop = if isSD then (if k == ExprBinarySub then OP.LOP_SUBRK else OP.LOP_DIVRK) else arithK
				bcbEmitABC(cBc, kop, target, if isSD then lc else rr, if isSD then rr else lc)
				hintTempType(ctx, rightId, rr, TY_NUM, 1)
			else
				local rl, rr = compileExprAuto(ctx, leftId), compileExprAuto(ctx, rightId)
				bcbEmitABC(cBc, BIN_ARITH[k], target, rl, rr)
				hintTempType(ctx, leftId, rl, TY_NUM, 1)
				hintTempType(ctx, rightId, rr, TY_NUM, 1)
			end
		end
	elseif k == ExprBinaryConcat then
		local args = D.popPool(ctx.concatPool)
		args[1], args[2] = leftId, rightId
		unrollConcats(ctx, args)
		local argc = #args
		local regs = allocReg(ctx, eid, argc)
		for i = 1, argc do
			compileExprTempTop(ctx, args[i], regs + i - 1)
		end
		D.pushPool(ctx.concatPool, args)
		bcbEmitABC(cBc, OP.LOP_CONCAT, target, regs, regs + argc - 1)
	elseif k >= ExprBinaryCompareNe and k <= ExprBinaryCompareGe then
		local jl = compileCompareJump(ctx, eid, false)
		bcbEmitABC(cBc, OP.LOP_LOADB, target, 0, 1)
		local tl = cBc.insnCount
		bcbEmitABC(cBc, OP.LOP_LOADB, target, 1, 0)
		patchJump(ctx, eid, jl, tl)
	elseif k == ExprBinaryAnd or k == ExprBinaryOr then
		local and_, clt = k == ExprBinaryAnd, cCT[leftId]
		if clt ~= nil and clt ~= CT_Unk then
			local branch = if and_ == CompilerFolding.isTruthfulVal(clt, cCV[leftId]) then rightId else leftId
			compileExpr(ctx, branch, target, tt)
		elseif not isConditionFast(leftId) and fastLocReg(ctx, rightId) >= 0 then
			local lop = if and_ then OP.LOP_AND else OP.LOP_OR
			bcbEmitABC(cBc, lop, target, compileExprAuto(ctx, leftId), fastLocReg(ctx, rightId))
		else
			local cid = if not isConditionFast(leftId) then getConstantIndex(ctx, rightId) else -1
			if cid >= 0 and cid <= 255 then
				bcbEmitABC(cBc, if and_ then OP.LOP_ANDK else OP.LOP_ORK, target, compileExprAuto(ctx, leftId), cid)
			else
				local reg, sj = if tt then target else allocReg(ctx, eid, 1), D.popPool(ctx.jumpListPool)
				compileConditionValue(ctx, leftId, reg, sj, not and_)
				compileExpr(ctx, rightId, reg, true)
				D.patchJumps(ctx, eid, sj, bcbEmitLabel(cBc))
				D.pushPool(ctx.jumpListPool, sj)
				if target ~= reg then
					bcbEmitABC(cBc, OP.LOP_MOVE, target, reg, 0)
				end
			end
		end
	else
		error("Unexpected binary operation")
	end
	ctx.regTop = oldTop
end

local function compileExprIfElse(ctx: Ctx, eid: number, target: number, tt: boolean)
	local d1, d2 = cNodes[eid], cNodes[eid + 1]
	local condId, trueId, falseId, condLoc = d1.y, d1.z, d2.x, d2.y
	if ctx.flagExpIfLocal and condLoc ~= 0 then
		local skipE, oldL, oldTop = CompilerFolding.isConstantTrue(cCT, cCV, condId), #ctx.localStack, ctx.regTop
		local reg, apc = allocReg(ctx, eid, 1), cBc.insnCount
		compileExpr(ctx, condId, reg, true)
		D.pushLocal(ctx, condLoc, reg, apc)
		local ej = if skipE then 0 else emitJump(OP.LOP_JUMPIFNOT, reg)
		compileExpr(ctx, trueId, target, tt)
		D.closeLocals(ctx, oldL)
		D.popLocals(ctx, oldL)
		ctx.regTop = oldTop
		if not skipE then
			local tl, el = emitJump(OP.LOP_JUMP, 0), bcbEmitLabel(cBc)
			compileExpr(ctx, falseId, target, tt)
			patchJump(ctx, eid, ej, el)
			patchJump(ctx, eid, tl, bcbEmitLabel(cBc))
		end
		return
	elseif isConstant(condId) then
		local br = if CompilerFolding.isConstantTrue(cCT, cCV, condId) then trueId else falseId
		compileExpr(ctx, br, target, tt)
		return
	end
	local creg = fastLocReg(ctx, condId)
	if creg >= 0 then
		local isOr = creg == fastLocReg(ctx, trueId)
		local other = if isOr then falseId else trueId
		if (isOr or creg == fastLocReg(ctx, falseId)) and (fastLocReg(ctx, other) >= 0 or isConstant(other)) then
			local cid = getConstantIndex(ctx, other)
			if cid >= 0 and cid <= 255 then
				bcbEmitABC(cBc, if isOr then OP.LOP_ORK else OP.LOP_ANDK, target, creg, cid)
			else
				local oldTop = ctx.regTop
				bcbEmitABC(cBc, if isOr then OP.LOP_OR else OP.LOP_AND, target, creg, compileExprAuto(ctx, other))
				ctx.regTop = oldTop
			end
			return
		end
	end
	local ej = D.popPool(ctx.jumpListPool)
	compileConditionValue(ctx, condId, nil, ej, false)
	compileExpr(ctx, trueId, target, tt)
	local tl, el = emitJump(OP.LOP_JUMP, 0), bcbEmitLabel(cBc)
	compileExpr(ctx, falseId, target, tt)
	D.patchJumps(ctx, eid, ej, el)
	D.pushPool(ctx.jumpListPool, ej)
	patchJump(ctx, eid, tl, bcbEmitLabel(cBc))
end

local function escapePercent(s: string): string
	return if string.find(s, "%", 1, true) then (string.gsub(s, "%%", "%%%%")) else s
end

local function compileExprInterpString(ctx: Ctx, eid: number, target: number, tt: boolean)
	local d = cNodes[eid]
	local sList, eList = d.y, d.z
	local sc, ec = cLists[sList], cLists[eList]
	local skippedSub, parts, p = 0, table.create(sc + ec), 0
	for i = 1, sc do
		p += 1
		parts[p] = escapePercent(cStrings[cLists[sList + i]])
		if i <= ec then
			local sub = cLists[eList + i]
			p += 1
			if cCT[sub] == CT.String then
				skippedSub, parts[p] = skippedSub + 1, escapePercent((cCV[sub] :: string?) or "")
			else
				parts[p] = "%*"
			end
		end
	end
	local fmtCid = bcbAddConstStr(cBc, table.concat(parts))
	checkConst(ctx, fmtCid, eid)
	local oldTop, regCnt = ctx.regTop, 2 + ec - skippedSub
	local base = if tt and target == oldTop - 1 then allocReg(ctx, eid, regCnt - 1) - 1 else allocReg(ctx, eid, regCnt)
	emitLoadK(ctx, base, fmtCid)
	local sk = 0
	for i = 1, ec do
		local sub = cLists[eList + i]
		if cCT[sub] ~= CT.String then
			compileExprTempTop(ctx, sub, base + 1 + i - sk)
		else
			sk += 1
		end
	end
	local fmCid = bcbAddConstStr(cBc, "format")
	checkConst(ctx, fmCid, eid)
	emitABCAux(OP.LOP_NAMECALL, base, base, FORMAT_HASH, fmCid)
	bcbEmitABC(cBc, OP.LOP_CALL, base, regCnt, 2)
	if target ~= base then
		bcbEmitABC(cBc, OP.LOP_MOVE, target, base, 0)
	end
	ctx.regTop = oldTop
end

function compileExprTable(ctx: Ctx, eid: number, target: number, tt: boolean, constructReg: number)
	local itemsL = cNodes[eid].y
	local itemCount = cLists[itemsL]
	if itemCount == 0 then
		local shape = ctx.tableShapes[eid] or EMPTY_SHAPE
		remark(ctx, "allocation: table hash %d", shape.hashSize)
		emitABCAux(OP.LOP_NEWTABLE, target, encodeHashSize(shape.hashSize), 0, shape.arraySize)
		return
	end
	local aSz, hSz, rSz, iSz = 0, 0, 0, 0
	for i = 0, itemCount - 1 do
		local ik = cLists[itemsL + i * 3 + 1]
		if ik == 0 then -- List
			aSz += 1
		else
			hSz, rSz = hSz + 1, rSz + (if ik == 1 then 1 else 0)
		end
	end
	if aSz == 0 and hSz > 0 then
		for i = 0, itemCount - 1 do
			local key = cLists[itemsL + i * 3 + 2]
			iSz += if cCT[key] == CT.Number and cCV[key] == iSz + 1 then 1 else 0
		end
		hSz, iSz = if hSz == rSz + iSz then rSz else hSz, if hSz == rSz + iSz then iSz else 0
	end
	local encH, oldTop, lastKV: any, hasLKV = encodeHashSize(hSz), ctx.regTop, nil, false
	local reg = if tt then target else allocReg(ctx, eid, 1)
	if aSz == 0 and iSz == 0 and hSz == rSz and rSz >= 1 and rSz <= 32 then
		local kv, order, shape = D.popPool(ctx.keyValMapPool), ctx.scratchKeyValOrder, ctx.scratchTableShape
		table.clear(order)
		for i = 0, itemCount - 1 do
			local base = itemsL + i * 3
			local keyId, valId = cLists[base + 2], cLists[base + 3]
			local kcid = bcbAddConstStr(cBc, cStrings[cNodes[keyId].y])
			checkConst(ctx, kcid, keyId)
			local vcid = getConstantIndex(ctx, valId)
			if kv[kcid] ~= -1 then
				if kv[kcid] == nil then
					order[#order + 1] = kcid
				end
				kv[kcid] = vcid
			end
		end
		local sLen, sHasC = #order, false
		for i = 1, sLen do
			local kcid = order[i]
			local vcid = kv[kcid]
			shape.keys[i], shape.constants[i], sHasC = kcid, vcid, sHasC or vcid >= 0
		end
		table.clear(order)
		shape.length, shape.hasConstants = sLen, sHasC
		local tid = cBc:addConstantTable(shape)
		checkConst(ctx, tid, eid)
		remark(ctx, "allocation: table template %d", hSz)
		lastKV, hasLKV = kv, sLen > 0
		if ctx.flagDebugClasses and constructReg ~= kInvalidReg then
			emitABCAux(OP.LOP_CONSTRUCT, reg, constructReg, 0, cBc:addConstructSlot(tid))
		elseif tid < 32768 then
			bcbEmitAD(cBc, OP.LOP_DUPTABLE, reg, tid)
		else
			table.clear(kv)
			hasLKV = false
			emitABCAux(OP.LOP_NEWTABLE, reg, encH, 0, 0)
		end
	else
		local lastBase = itemsL + (itemCount - 1) * 3
		local lastIsVar = cLists[lastBase + 1] == 0 and cNodes[cLists[lastBase + 3]].x == ExprVarargs
		local aAlloc = aSz - (if lastIsVar then 1 else 0) + iSz
		if ctx.needsRemarks then
			local fmt = if hSz == 0
				then "allocation: table array %d"
				elseif aAlloc == 0 then "allocation: table hash %d"
				else "allocation: table hash %d array %d"
			remark(ctx, fmt, if hSz == 0 then aAlloc else hSz, aAlloc)
		end
		emitABCAux(OP.LOP_NEWTABLE, reg, encH, 0, aAlloc)
	end
	local chunkSz = math.min(16, aSz)
	local chunkReg, chunkCur, arrIdx, multRet = allocReg(ctx, eid, chunkSz), 0, 1, false
	for i = 0, itemCount - 1 do
		local base = itemsL + i * 3
		local keyId, valId = cLists[base + 2], cLists[base + 3]
		if hasLKV and lastKV ~= nil and keyId ~= 0 and cNodes[keyId].x == ExprConstantString then
			local vcid = lastKV[bcbAddConstStr(cBc, cStrings[cNodes[keyId].y])]
			if vcid ~= nil and vcid >= 0 then
				continue
			end
		end
		fastDbgNode(ctx, valId)
		if ctx.coverageLevel >= 2 then
			bcbEmitABC(cBc, OP.LOP_COVERAGE, 0, 0, 0)
		end
		if chunkCur > 0 and (keyId ~= 0 or chunkCur == chunkSz) then
			emitABCAux(OP.LOP_SETLIST, reg, chunkReg, chunkCur + 1, arrIdx)
			arrIdx, chunkCur = arrIdx + chunkCur, 0
		end
		if keyId ~= 0 then
			local rsiTop = ctx.regTop
			local lvK, lvR, lvA, lvKey, lvSt, lvFi = compileLValueIndexUnboxed(ctx, reg, keyId)
			compileLValueUseUnboxed(ctx, lvK, lvR, lvA, lvKey, lvSt, lvFi, compileExprAuto(ctx, valId), true, 0)
			ctx.regTop = rsiTop
		else
			if i + 1 == itemCount then
				multRet = compileExprTempMultRet(ctx, valId, chunkReg + chunkCur)
			else
				compileExprTempTop(ctx, valId, chunkReg + chunkCur)
			end
			chunkCur += 1
		end
	end
	if chunkCur > 0 then
		emitABCAux(OP.LOP_SETLIST, reg, chunkReg, if multRet then 0 else chunkCur + 1, arrIdx)
	end
	if lastKV ~= nil then
		D.pushPool(ctx.keyValMapPool, lastKV)
	end
	if target ~= reg then
		bcbEmitABC(cBc, OP.LOP_MOVE, target, reg, 0)
	end
	ctx.regTop = oldTop
end

local function compileExprIndexName(ctx: Ctx, eid: number, target: number, tt: boolean?)
	fastDbgNode(ctx, eid)
	local d1, d2 = cNodes[eid], cNodes[eid + 1]
	local innerId, rootId, id1N, id2N = d1.y, 0, 0, 0
	local innerD = cNodes[innerId]
	if innerD.x == ExprIndexName and cNodes[innerD.y].x == ExprGlobal then
		rootId, id1N, id2N = innerD.y, innerId, eid
	elseif innerD.x == ExprGlobal then
		rootId, id1N = innerId, eid
	end
	if rootId ~= 0 and ctx.optimizationLevel >= 1 and (ctx.globals[cNodes[rootId].y] or 0) == 0 then
		if
			ctx.flagDebugClasses
			and (bit32.btest(cNodes[id1N + 1].z, 1) or (id2N ~= 0 and bit32.btest(cNodes[id2N + 1].z, 1)))
		then
			local loc = cLocs[eid]
			D.raiseCompileError(ctx, loc.x, loc.y, "Attempt to access private field of a global")
		end
		local id0 = addConstSym(ctx, cNodes[rootId].y)
		local id1 = addConstSym(ctx, cNodes[id1N].z)
		local id2 = if id2N ~= 0 then addConstSym(ctx, cNodes[id2N].z) else nil
		checkConst(ctx, math.min(id0, id1, id2 or 0), eid)
		if tryEmitImport(ctx, target, id0, id1, id2) then
			return
		end
	end
	local oldTop, locReg = ctx.regTop, fastLocReg(ctx, innerId)
	local reg = if locReg >= 0
		then locReg
		elseif tt then compileExprAutoTemp(ctx, innerId, target)
		else compileExprAuto(ctx, innerId)
	fastDbgOff(ctx, d2.x)
	if ctx.flagDebugClasses and bit32.btest(d2.z, 1) then
		D.compilePrivateFieldAccess(ctx, eid, target, reg, false)
	else
		local cid, h = addConstSym(ctx, d1.z)
		checkConst(ctx, cid, eid)
		emitABCAux(OP.LOP_GETTABLEKS, target, reg, h, cid)
		hintTempType(ctx, innerId, reg, TY_TBL, 2)
	end
	ctx.regTop = oldTop
end

local function compileExprIndexExpr(ctx: Ctx, eid: number, target: number)
	local oldTop, d = ctx.regTop, cNodes[eid]
	local exprId, idxId = d.y, d.z
	local ct, cv = cCT[idxId] or CT_Unk, cCV[idxId]
	if ct == CT.Number and (cv :: number) >= 1 and (cv :: number) <= 256 and math.floor(cv :: number) == cv then
		local rt = compileExprAuto(ctx, exprId)
		fastDbgNode(ctx, idxId)
		bcbEmitABC(cBc, OP.LOP_GETTABLEN, target, rt, (cv :: number) - 1)
		hintTempType(ctx, exprId, rt, TY_TBL, 1)
	elseif ct == CT.String then
		local iname = (cv :: string?) or ""
		local cid = bcbAddConstStr(cBc, iname)
		checkConst(ctx, cid, eid)
		local rt = compileExprAuto(ctx, exprId)
		fastDbgNode(ctx, idxId)
		emitABCAux(OP.LOP_GETTABLEKS, target, rt, BytecodeBuilder.getStringHash(iname), cid)
		hintTempType(ctx, exprId, rt, TY_TBL, 2)
	else
		local rt, ri = compileExprAuto(ctx, exprId), compileExprAuto(ctx, idxId)
		bcbEmitABC(cBc, OP.LOP_GETTABLE, target, rt, ri)
		hintTempType(ctx, exprId, rt, TY_TBL, 1)
		hintTempType(ctx, idxId, ri, TY_NUM, 1)
	end
	ctx.regTop = oldTop
end

local function compileExprConstant(ctx: Ctx, id: number, ct: number, cv: any, target: number)
	if ct == CT.Nil then
		bcbEmitABC(cBc, OP.LOP_LOADNIL, target, 0, 0)
	elseif ct == CT.Boolean then
		bcbEmitABC(cBc, OP.LOP_LOADB, target, if cv then 1 else 0, 0)
	elseif ct == CT.Number then
		local d = cv :: number
		if d >= -32768 and d <= 32767 and math.floor(d) == d and (d ~= 0 or 1 / d > 0) then
			bcbEmitAD(cBc, OP.LOP_LOADN, target, d)
			return
		end
		local cid = bcbAddConstNum(cBc, d)
		checkConst(ctx, cid, id)
		emitLoadK(ctx, target, cid)
	elseif ct == CT.String then
		local cid = bcbAddConstStr(cBc, (cv :: string?) or "")
		checkConst(ctx, cid, id)
		emitLoadK(ctx, target, cid)
	else
		local cid = getConstantIndex(ctx, id, ct, cv)
		if cid >= 0 then
			emitLoadK(ctx, target, cid)
		end
	end
end

function compileExprVarargs(ctx: Ctx, eid: number, target: number, tc: number, mr: boolean?)
	fastDbgNode(ctx, eid)
	bcbEmitABC(cBc, OP.LOP_GETVARARGS, target, if mr then 0 else tc + 1, 0)
end

function compileExpr(ctx: Ctx, id: number, target: number, targetTemp: boolean?)
	local isTT = targetTemp == true
	fastDbgNode(ctx, id)
	if ctx.coverageLevel >= 2 then
		bcbEmitABC(cBc, OP.LOP_COVERAGE, 0, 0, 0)
	end
	local ct = cCT[id]
	if ct ~= nil and ct ~= CT_Unk then
		compileExprConstant(ctx, id, ct, cCV[id], target)
		return
	end
	local d = cNodes[id]
	local k = d.x
	if k <= ExprVarargs then
		if k == ExprLocal then
			local lid, ex = d.y, ctx.exports
			local isEx = ctx.flagExportValue and bit32.btest(cLFlags[lid], 2) and not ex.exportedClasses[lid]
			if isEx and (not ctx.flags.LuauOptimizeExportTable or not ex.exportedFunctions[lid]) then
				local cid, h = addConstSym(ctx, cLName[lid])
				checkConst(ctx, cid, id)
				local tr = D.getLocalReg(ctx, ctx.exportTableLocalId)
				if tr < 0 then
					bcbEmitABC(cBc, OP.LOP_GETUPVAL, target, D.getUpval(ctx, ctx.exportTableLocalId), 0)
					tr = target
				end
				emitABCAux(OP.LOP_GETTABLEKS, target, tr, h, cid)
			elseif cLA[lid] then
				if ctx.optimizationLevel == 0 or target ~= cLR[lid] then
					bcbEmitABC(cBc, OP.LOP_MOVE, target, cLR[lid], 0)
				end
			else
				bcbEmitABC(cBc, OP.LOP_GETUPVAL, target, D.getUpval(ctx, lid), 0)
			end
		elseif k == ExprConstantNumber then
			local cid = bcbAddConstNum(cBc, cNumbers[d.y])
			checkConst(ctx, cid, id)
			emitLoadK(ctx, target, cid)
		elseif k == ExprConstantString then
			local cid = bcbAddConstStr(cBc, cStrings[d.y])
			checkConst(ctx, cid, id)
			emitLoadK(ctx, target, cid)
		elseif k == ExprGlobal then
			local gsym = d.y
			if ctx.optimizationLevel >= 1 and (ctx.globals[gsym] or 0) ~= GlobalState.Written then
				local id0 = addConstSym(ctx, gsym)
				checkConst(ctx, id0, id)
				if tryEmitImport(ctx, target, id0) then
					return
				end
			end
			local cid, h = addConstSym(ctx, gsym)
			checkConst(ctx, cid, id)
			emitABCAux(OP.LOP_GETGLOBAL, target, 0, h, cid)
		elseif k == ExprConstantBool then
			bcbEmitABC(cBc, OP.LOP_LOADB, target, d.y, 0)
		elseif k == ExprConstantNil then
			bcbEmitABC(cBc, OP.LOP_LOADNIL, target, 0, 0)
		elseif k == ExprGroup then
			compileExpr(ctx, d.y, target, isTT)
		elseif k == ExprVarargs then
			compileExprVarargs(ctx, id, target, 1)
		else
			error("Unknown expression type: " .. tostring(k))
		end
	elseif k >= ExprBinaryAdd and k <= ExprBinaryOr then
		compileExprBinary(ctx, id, target, isTT)
	elseif k == ExprCall or k == ExprMethodCall or k == ExprTableCall then
		compileExprCall(ctx, id, target, 1, isTT and target == ctx.regTop - 1)
	elseif k == ExprIndexName then
		compileExprIndexName(ctx, id, target, isTT)
	elseif k == ExprIndexExpr then
		compileExprIndexExpr(ctx, id, target)
	elseif k == ExprTable then
		compileExprTable(ctx, id, target, isTT, kInvalidReg)
	elseif k >= ExprUnaryNot and k <= ExprUnaryLen then
		local oldTop = ctx.regTop
		bcbEmitABC(cBc, UNARY_OPS[k], target, compileExprAuto(ctx, d.y), 0)
		ctx.regTop = oldTop
	elseif k == ExprFunction then
		compileExprFunction(ctx, id, target)
	elseif k == ExprIfElse then
		compileExprIfElse(ctx, id, target, isTT)
	elseif k == ExprTypeAssertion or k == ExprInstantiate then
		compileExpr(ctx, d.y, target, isTT)
	elseif k == ExprInterpString then
		compileExprInterpString(ctx, id, target, isTT)
	else
		error("Unknown expression type: " .. tostring(k))
	end
end

function compileExprAutoTemp(ctx: Ctx, id: number, target: number, forbidden: number?): number
	if ctx.optimizationLevel == 0 then
		compileExpr(ctx, id, target, true)
		return target
	end
	local marker = cBc.insnCount
	compileExpr(ctx, id, target, true)
	if cBc.insnCount == marker + 1 then
		local insn = buffer.readu32(cBc.insnBuf, marker * 4)
		if bit32.band(insn, 0xff) == OP.LOP_MOVE and bit32.band(bit32.rshift(insn, 8), 0xff) == target then
			local src = bit32.band(bit32.rshift(insn, 16), 0xff)
			if not ctx.regCaptured[src] and src ~= (forbidden or kInvalidReg) then
				bcbUndoEmit(cBc, OP.LOP_MOVE)
				return src
			end
		end
	end
	return target
end

function compileExprAuto(ctx: Ctx, id: number): number
	local d = cNodes[id]
	local k = d.x
	if k == ExprLocal then
		local lid = d.y
		if cLA[lid] then
			return cLR[lid]
		end
	elseif k == ExprGroup or k == ExprTypeAssertion then
		local reg = D.getExprLocalReg(ctx, id)
		if reg >= 0 then
			return reg
		end
	end
	return compileExprAutoTemp(ctx, id, allocReg(ctx, id, 1))
end

local function compileExprSide(ctx: Ctx, id: number)
	local k = cNodes[id].x
	if k == ExprLocal or k == ExprGlobal or k == ExprVarargs or k == ExprFunction or isConstant(id) then
		return
	end
	if k ~= ExprCall and k ~= ExprMethodCall and k ~= ExprTableCall then
		remark(ctx, "expression only compiled for side effects")
	end
	local oldTop = ctx.regTop
	compileExprAuto(ctx, id)
	ctx.regTop = oldTop
end

local function compileExprTempN(ctx: Ctx, id: number, target: number, tc: number, top: boolean)
	if tc == 255 then
		local loc = cLocs[id]
		D.raiseCompileError(ctx, loc.x, loc.y, "Exceeded result count limit; simplify the code to compile")
	end
	local k = cNodes[id].x
	if k == ExprCall or k == ExprMethodCall or k == ExprTableCall then
		compileExprCall(ctx, id, target, tc, top)
	elseif k == ExprVarargs then
		compileExprVarargs(ctx, id, target, tc)
	else
		compileExpr(ctx, id, target, true)
		emitNil(target + 1, tc - 1)
	end
end

local function compileExprListTemp(ctx: Ctx, listId: number, target: number, tc: number, top: boolean)
	local sz = cLists[listId]
	if sz == 0 then
		emitNil(target, tc)
	elseif sz >= tc then
		for i = 1, tc do
			compileExpr(ctx, cLists[listId + i], target + i - 1, true)
		end
		for i = tc + 1, sz do
			compileExprSide(ctx, cLists[listId + i])
		end
	else
		for i = 1, sz - 1 do
			compileExpr(ctx, cLists[listId + i], target + i - 1, true)
		end
		compileExprTempN(ctx, cLists[listId + sz], target + sz - 1, tc - (sz - 1), top)
	end
end

function compileExprTempMultRet(ctx: Ctx, id: number, target: number): boolean
	local k = cNodes[id].x
	if k == ExprCall or k == ExprMethodCall or k == ExprTableCall or k == ExprVarargs then
		local isCall = k ~= ExprVarargs
		if isCall and ctx.optimizationLevel >= 2 and not isExprMultRet(ctx, id) then
			compileExpr(ctx, id, target, true)
			return false
		end
		local oldTop = ctx.regTop
		ctx.regTop = target
		if isCall then
			compileExprCall(ctx, id, target, 0, true, true)
		else
			compileExprVarargs(ctx, id, target, 0, true)
		end
		ctx.regTop = oldTop
		return true
	end
	compileExpr(ctx, id, target, true)
	return false
end

function compileExprTempTop(ctx: Ctx, id: number, target: number)
	local oldTop = ctx.regTop
	ctx.regTop = target + 1
	compileExpr(ctx, id, target, true)
	ctx.regTop = oldTop
end

local function compileExprFastcallN(
	ctx: Ctx,
	eid: number,
	target: number,
	tc: number,
	top: boolean,
	mr: boolean,
	regs: number,
	bfid: number,
	bfk: number?
)
	local k, d = bfk or -1, cNodes[eid]
	local funcId, argsL = d.y, d.z
	local ac = cLists[argsL]
	local is2K = k >= 0 or (ac == 2 and isConstant(cLists[argsL + 2]))
	local opc = if ac == 1
		then OP.LOP_FASTCALL1
		elseif is2K then OP.LOP_FASTCALL2K
		elseif ac == 2 then OP.LOP_FASTCALL2
		else OP.LOP_FASTCALL3
	local a0, a1, a2 = 0, 0, 0
	for i = 1, ac do
		local argId, val: number = cLists[argsL + i], 0
		if i > 1 and opc == OP.LOP_FASTCALL2K then
			val = getConstantIndex(ctx, argId)
			checkConst(ctx, val, eid)
		else
			val = fastLocReg(ctx, argId)
			if val < 0 then
				local dst, saved = regs + i, ctx.regTop
				ctx.regTop = dst + 1
				val = compileExprAutoTemp(ctx, argId, dst)
				ctx.regTop = saved
			end
		end
		if i == 1 then
			a0 = val
		elseif i == 2 then
			a1 = val
		else
			a2 = val
		end
	end
	local fcL = bcbEmitLabel(cBc)
	bcbEmitABC(cBc, opc, bfid, a0, 0)
	if opc == OP.LOP_FASTCALL3 then
		bcbEmitAux(cBc, bit32.bor(a1, bit32.lshift(a2, 8)))
	elseif opc ~= OP.LOP_FASTCALL1 then
		bcbEmitAux(cBc, if k >= 0 then k else a1)
	end
	if a0 ~= regs + 1 then
		bcbEmitABC(cBc, OP.LOP_MOVE, regs + 1, a0, 0)
	end
	for i = 2, ac do
		local av = if i == 2 then a1 else a2
		if opc == OP.LOP_FASTCALL2K then
			emitLoadK(ctx, regs + i, av)
		elseif av ~= regs + i then
			bcbEmitABC(cBc, OP.LOP_MOVE, regs + i, av, 0)
		end
	end
	compileExpr(ctx, funcId, regs, true)
	D.patchSkipCOrThrow(ctx, funcId, fcL, bcbEmitLabel(cBc))
	bcbEmitABC(cBc, OP.LOP_CALL, regs, ac + 1, if mr then 0 else tc + 1)
	finishCall(target, regs, tc, top)
end

function compileExprCall(ctx: Ctx, eid: number, target: number, tc: number, targetTop: boolean?, multRet: boolean?)
	local isTop, isMR, d, optL = targetTop == true, multRet == true, cNodes[eid], ctx.optimizationLevel
	assert(tc < 255 and (not isTop or target + tc == ctx.regTop), "invalid call target")
	fastDbgNode(ctx, eid)
	local ck, funcId, argsL = d.x, d.y, d.z
	local isSelf = ck == ExprMethodCall
	local isTableCall = ck == ExprTableCall
	if ctx.flags.LuauCompileRequireNoInline and not isSelf then
		local fd = cNodes[funcId]
		if fd.x == ExprGlobal then
			ctx.hasRequire = ctx.hasRequire or cStrings[fd.y] == "require"
		end
	end
	if
		optL >= 2
		and not isSelf
		and (ctx.hasInlineable or ctx.needsRemarks)
		and D.tryInlineCallExpr(ctx, eid, d, target, tc, isMR)
	then
		return
	end
	local oldTop, ac = ctx.regTop, cLists[argsL]
	local sOff = if isSelf then 1 else 0
	local regCnt = math.max(1 + sOff + ac, tc)
	local regs = if isTop then allocReg(ctx, eid, regCnt - tc) - tc else allocReg(ctx, eid, regCnt)
	local bfid = if optL >= 1 and not isSelf and (ctx.builtins[eid] or 0) ~= 0 then ctx.builtins[eid] else -1
	if bfid >= 0 and ctx.needsRemarks then
		local bo, bm = CompilerBuiltins.getBuiltin(funcId, ctx.tree, ctx.globals, ctx.vars)
		if bm ~= nil then
			local suf = if ac > 0 and isExprMultRet(ctx, cLists[argsL + ac]) then "+" else ""
			remark(ctx, "builtin %s%s/%d%s", if bo ~= nil then bo .. "." else "", bm, ac, suf)
		end
	end
	if bfid == Builtins.LBF_SELECT_VARARG then
		if not isMR and tc == 1 then
			local arg0 = cLists[argsL + 1]
			local areg = fastLocReg(ctx, arg0)
			if areg < 0 then
				areg = regs + 1
				compileExprTempTop(ctx, arg0, areg)
			end
			local fcL = bcbEmitLabel(cBc)
			bcbEmitABC(cBc, OP.LOP_FASTCALL1, Builtins.LBF_SELECT_VARARG, areg, 0)
			compileExpr(ctx, funcId, regs, true)
			if areg ~= regs + 1 then
				bcbEmitABC(cBc, OP.LOP_MOVE, regs + 1, areg, 0)
			end
			bcbEmitABC(cBc, OP.LOP_GETVARARGS, regs + 2, 0, 0)
			D.patchSkipCOrThrow(ctx, funcId, fcL, bcbEmitLabel(cBc))
			bcbEmitABC(cBc, OP.LOP_CALL, regs, 0, 2)
			finishCall(target, regs, 1, isTop)
			ctx.regTop = oldTop
			return
		end
		bfid = -1
	elseif
		bfid == Builtins.LBF_BIT32_EXTRACT
		and ac == 3
		and cCT[cLists[argsL + 2]] == CT.Number
		and cCT[cLists[argsL + 3]] == CT.Number
	then
		local fi, wi = math.modf(cCV[cLists[argsL + 2]] :: number), math.modf(cCV[cLists[argsL + 3]] :: number)
		if fi >= 0 and wi > 0 and fi + wi <= 32 then
			local cid = bcbAddConstNum(cBc, bit32.bor(fi, bit32.lshift(wi - 1, 5)))
			checkConst(ctx, cid, eid)
			compileExprFastcallN(ctx, eid, target, tc, isTop, isMR, regs, Builtins.LBF_BIT32_EXTRACTK, cid)
			ctx.regTop = oldTop
			return
		end
	end
	if bfid >= 0 and ac >= 1 and ac <= 3 then
		if
			ac <= 2
			or fastLocReg(ctx, cLists[argsL + 1]) >= 0
			or fastLocReg(ctx, cLists[argsL + 2]) >= 0
			or fastLocReg(ctx, cLists[argsL + 3]) >= 0
		then
			local lastM = isExprMultRet(ctx, cLists[argsL + ac])
			local info = if lastM and optL >= 2 then CompilerBuiltins.getBuiltinInfo(bfid) else nil
			if
				not lastM
				or (info ~= nil and ac == info.params and bit32.btest(info.flags, CompilerBuiltins.Flag_NoneSafe))
			then
				compileExprFastcallN(ctx, eid, target, tc, isTop, isMR, regs, bfid)
				ctx.regTop = oldTop
				return
			end
		end
	end
	local fastPcall = -1
	if optL >= 1 and not isSelf then
		local fd = cNodes[funcId]
		if fd.x == ExprGlobal and (ctx.globals[fd.y] or 0) ~= GlobalState.Written then
			local gn = cStrings[fd.y]
			fastPcall = if gn == "pcall" and ac >= 1 then 0 elseif gn == "xpcall" and ac >= 2 then 1 else -1
		end
	end
	local selfreg, multCall, constructCall = 0, false, false
	if isSelf then
		local fiExpr = cNodes[funcId].y
		selfreg = fastLocReg(ctx, fiExpr)
		if selfreg < 0 then
			selfreg = regs
			compileExprTempTop(ctx, fiExpr, selfreg)
		end
	elseif bfid < 0 and fastPcall < 0 then
		compileExprTempTop(ctx, funcId, regs)
	end
	if ctx.flagDebugClasses and not isSelf and isTableCall and bfid < 0 and fastPcall < 0 then
		local saved = ctx.regTop
		ctx.regTop = regs + 2
		compileExprTable(ctx, cLists[argsL + 1], regs + 1, true, regs)
		ctx.regTop, constructCall = saved, true
	elseif ac > 0 then
		for i = 1, ac - 1 do
			compileExprTempTop(ctx, cLists[argsL + i], regs + sOff + i)
		end
		multCall = compileExprTempMultRet(ctx, cLists[argsL + ac], regs + sOff + ac)
	end
	fastDbgOff(ctx, cLocs[funcId].y)
	if isSelf then
		local fi1, fi2 = cNodes[funcId], cNodes[funcId + 1]
		fastDbgOff(ctx, fi2.x)
		if ctx.flagDebugClasses and bit32.btest(fi2.z, 1) then
			D.compilePrivateFieldAccess(ctx, funcId, regs, selfreg, true)
		else
			local cid, h = addConstSym(ctx, fi1.z)
			checkConst(ctx, cid, funcId)
			emitABCAux(OP.LOP_NAMECALL, regs, selfreg, h, cid)
			hintTempType(ctx, fi1.y, selfreg, TY_TBL, 2)
		end
	elseif bfid >= 0 or fastPcall >= 0 then
		local fcL, isP = bcbEmitLabel(cBc), fastPcall >= 0
		local fop, fa, fb =
			if isP then OP.LOP_FASTPCALL else OP.LOP_FASTCALL,
			if isP then fastPcall else bfid,
			if isP then ac - (if multCall then 1 else 0) else 0
		bcbEmitABC(cBc, fop, fa, fb, 0)
		compileExpr(ctx, funcId, regs, true)
		D.patchSkipCOrThrow(ctx, funcId, fcL, bcbEmitLabel(cBc))
	end
	local jumpL = bcbEmitLabel(cBc)
	if constructCall then
		bcbEmitABC(cBc, OP.LOP_FINCONSTRUCT, regs + 1, 0, 0)
	end
	local callL, cf = bcbEmitLabel(cBc), ctx.currentFunctionRec
	local nArgs, nRets = if multCall then 0 else sOff + ac + 1, if isMR then 0 else tc + 1
	local useFB = bfid < 0
		and fastPcall < 0
		and cf ~= nil
		and cf.functionDepth ~= 0
		and not multCall
		and not isMR
		and not constructCall
	if useFB then
		emitABCAux(OP.LOP_CALLFB, regs, nArgs, nRets, cBc:addCallTargetSlot(cBc.insnCount))
	else
		bcbEmitABC(cBc, OP.LOP_CALL, regs, nArgs, nRets)
	end
	if constructCall then
		D.patchSkipCOrThrow(ctx, eid, jumpL, callL)
	end
	finishCall(target, regs, tc, isTop)
	ctx.regTop = oldTop
end

local function shouldShareClosure(ctx: Ctx, funcId: number): boolean
	local cache = ctx.shareClosureCache
	if cache[funcId] ~= nil then
		return cache[funcId]
	elseif ctx.shareClosureVisiting[funcId] then
		return true
	end
	local f = ctx.functions[funcId]
	if not f then
		return false
	elseif ctx.flagDebugClasses and ctx.enclosingClasses[funcId] ~= nil then
		cache[funcId] = false
		return false
	end
	ctx.shareClosureVisiting[funcId] = true
	local vo, vw, vi, res = ctx.vars.owner, ctx.vars.written, ctx.vars.init, true
	for _, uv in f.upvals do
		if uv == kInvalidUpvalue then
			continue
		elseif vo[uv] == nil or vw[uv] then
			res = false
			break
		end
		if cLDepth[uv] ~= 0 or cLLoopDepth[uv] ~= 0 then
			local uf = if vi[uv] ~= 0 and cNodes[vi[uv]].x == ExprFunction then vi[uv] else 0
			if uf == 0 or (uf ~= funcId and not shouldShareClosure(ctx, uf)) then
				res = false
				break
			end
		end
	end
	ctx.shareClosureVisiting[funcId], cache[funcId] = nil, res
	return res
end

function compileExprFunction(ctx: Ctx, eid: number, target: number, classReg: number?)
	local oldTop, loc = ctx.regTop, cLocs[eid]
	local f = assert(ctx.functions[eid], "missing function info")
	local pid = cBc:addChildFunction(f.id)
	if pid < 0 then
		D.raiseCompileError(ctx, loc.x, loc.y, "Exceeded closure limit; simplify the code to compile")
	end
	local upvals, capTypes, capData = f.upvals, ctx.captureTypes, ctx.captureData
	local upvalCount = #upvals
	if upvalCount > 0 then
		local rClass, startUv = classReg or kInvalidReg, 1
		if ctx.flagDebugClasses and ctx.enclosingClasses[eid] then
			local cc = #ctx.enclosingClasses[eid]
			for j = 1, cc - 1 do
				capTypes[j], capData[j] = Captures.LCT_UPVAL, j - 1
			end
			local hasC = rClass ~= kInvalidReg
			capTypes[cc] = if hasC then Captures.LCT_VAL else Captures.LCT_UPVAL
			capData[cc], startUv = if hasC then rClass else cc - 1, cc + 1
		end
		local vw = ctx.vars.written
		for i = startUv, upvalCount do
			local uv = upvals[i]
			if cLA[uv] then
				capTypes[i], capData[i] = if not vw[uv] then Captures.LCT_VAL else Captures.LCT_REF, cLR[uv]
			elseif ctx.locstantTypes[uv] ~= nil and ctx.locstantTypes[uv] ~= CT_Unk then
				local cReg = allocReg(ctx, eid, 1)
				compileExprConstant(ctx, eid, ctx.locstantTypes[uv], ctx.locstantVals[uv], cReg)
				capTypes[i], capData[i] = Captures.LCT_VAL, cReg
			else
				capTypes[i], capData[i] = Captures.LCT_UPVAL, D.getUpval(ctx, uv)
			end
		end
		if ctx.flagDebugClasses and upvalCount >= kMaxUpvalueCount then
			local fnRec = cFuncRecs[cNodes[eid].z]
			local dn = if fnRec.debugname ~= 0 then cStrings[fnRec.debugname] else ""
			local fmt = "Out of upvalue registers when trying to allocate %s: exceeded limit %d"
			D.raiseCompileError(ctx, loc.x, loc.y, string.format(fmt, dn, kMaxUpvalueCount))
		end
	end
	local shared = -1
	if ctx.optimizationLevel >= 1 and shouldShareClosure(ctx, eid) and not ctx.setfenvUsed then
		local cid = cBc:addConstantClosure(f.id)
		shared = if cid >= 0 and cid < 32768 then cid else -1
	end
	if shared < 0 then
		remark(ctx, "allocation: closure with %d upvalues", upvalCount)
	end
	local cop, cd = if shared >= 0 then OP.LOP_DUPCLOSURE else OP.LOP_NEWCLOSURE, if shared >= 0 then shared else pid
	bcbEmitAD(cBc, cop, target, cd)
	for i = 1, upvalCount do
		bcbEmitABC(cBc, OP.LOP_CAPTURE, capTypes[i], capData[i], 0)
	end
	ctx.regTop = oldTop
end

function compileLValueIndexUnboxed(
	ctx: Ctx,
	reg: number,
	indexId: number
): (number, number, number, any, number, number)
	local ct, cv, loc = cCT[indexId] or CT_Unk, cCV[indexId], cLocs[indexId]
	if ct == CT.Number and (cv :: number) >= 1 and (cv :: number) <= 256 and math.floor(cv :: number) == cv then
		return LV_IDXNUM, reg, math.floor(cv :: number) - 1, nil, loc.x, loc.y
	elseif ct == CT.String then
		return LV_IDXN, reg, 0, cv :: string, loc.x, loc.y
	end
	return LV_IDXE, reg, compileExprAuto(ctx, indexId), nil, loc.x, loc.y
end

function compileLValueUnboxed(ctx: Ctx, id: number): (number, number, number, any, number, number)
	fastDbgNode(ctx, id)
	local d, loc = cNodes[id], cLocs[id]
	local k = d.x
	if k == ExprLocal then
		local lid = d.y
		if
			ctx.flagExportValue
			and bit32.btest(cLFlags[lid], 2)
			and (not ctx.flags.LuauOptimizeExportTable or not ctx.exports.exportedFunctions[lid])
		then
			return LV_IDXN, D.getExportTableReg(ctx, id), 0, cLName[lid], loc.x, loc.y
		elseif cLA[lid] then
			return LV_LOC, cLR[lid], 0, nil, loc.x, loc.y
		end
		return LV_UPV, 0, D.getUpval(ctx, lid), nil, loc.x, loc.y
	elseif k == ExprGlobal then
		return LV_GLB, 0, 0, d.y, loc.x, loc.y
	elseif k == ExprIndexName then
		if ctx.flagDebugClasses and bit32.btest(cNodes[id + 1].z, 1) then
			return LV_PRIV, compileExprAuto(ctx, d.y), d.z, nil, loc.x, loc.y
		end
		return LV_IDXN, compileExprAuto(ctx, d.y), 0, d.z, loc.x, loc.y
	elseif k == ExprIndexExpr then
		return compileLValueIndexUnboxed(ctx, compileExprAuto(ctx, d.y), d.z)
	end
	error("Unknown assignment expression")
end

function compileLValueUseUnboxed(
	ctx: Ctx,
	k: number,
	lr: number,
	la: number,
	lkey: any,
	s: number,
	f: number,
	reg: number,
	set: boolean,
	tid: number
)
	fastDbgOff(ctx, s)
	if k == LV_LOC then
		bcbEmitABC(cBc, OP.LOP_MOVE, if set then lr else reg, if set then reg else lr, 0)
	elseif k == LV_UPV then
		bcbEmitABC(cBc, if set then OP.LOP_SETUPVAL else OP.LOP_GETUPVAL, reg, la, 0)
	elseif k == LV_GLB or k == LV_IDXN then
		local cid: number, h: number
		if type(lkey) == "number" then
			cid, h = addConstSym(ctx, lkey)
		else
			local str = (lkey :: string?) or ""
			cid, h = bcbAddConstStr(cBc, str), BytecodeBuilder.getStringHash(str)
		end
		if cid < 0 then
			D.raiseCompileError(ctx, s, f, "Exceeded constant limit; simplify the code to compile")
		end
		if k == LV_GLB then
			emitABCAux(if set then OP.LOP_SETGLOBAL else OP.LOP_GETGLOBAL, reg, 0, h, cid)
		else
			emitABCAux(if set then OP.LOP_SETTABLEKS else OP.LOP_GETTABLEKS, reg, lr, h, cid)
			if tid ~= 0 and cNodes[tid].x == ExprIndexName then
				hintTempType(ctx, cNodes[tid].y, lr, TY_TBL, 2)
			end
		end
	elseif k == LV_IDXNUM then
		bcbEmitABC(cBc, if set then OP.LOP_SETTABLEN else OP.LOP_GETTABLEN, reg, lr, la)
		if tid ~= 0 then
			hintTempType(ctx, cNodes[tid].y, lr, TY_TBL, 1)
		end
	elseif k == LV_IDXE then
		bcbEmitABC(cBc, if set then OP.LOP_SETTABLE else OP.LOP_GETTABLE, reg, lr, la)
		if tid ~= 0 then
			local te = cNodes[tid]
			hintTempType(ctx, te.y, lr, TY_TBL, 1)
			hintTempType(ctx, te.z, la, TY_NUM, 1)
		end
	elseif k == LV_PRIV and ctx.flagDebugClasses then
		local off, nest, isStat = D.computePrivateFieldInfo(ctx, la, s, f)
		if isStat and set then
			D.raiseCompileError(ctx, s, f, "Attempt to assign static field of a class")
		end
		local pop = if set then OP.LOP_SETPRIVATEFIELD else OP.LOP_GETPRIVATEFIELD
		emitABCAux(pop, reg, lr, nest, off)
	else
		error("Unexpected lvalue kind")
	end
end

return table.freeze({
	bind = bind,
	setActiveCtx = setActiveCtx,
	BIN_ARITH = BIN_ARITH,
	BIN_ARITHK = BIN_ARITHK,
	tryEmitImport = tryEmitImport,
	getFunctionExpr = getFunctionExpr,
	isExprMultRet = isExprMultRet,
	unrollConcats = unrollConcats,
	compileConditionValue = compileConditionValue,
	compileExpr = compileExpr,
	compileExprAutoTemp = compileExprAutoTemp,
	compileExprAuto = compileExprAuto,
	compileExprSide = compileExprSide,
	compileExprTempN = compileExprTempN,
	compileExprListTemp = compileExprListTemp,
	compileExprTempMultRet = compileExprTempMultRet,
	compileExprTempTop = compileExprTempTop,
	compileExprVarargs = compileExprVarargs,
	compileExprCall = compileExprCall,
	compileExprFunction = compileExprFunction,
	compileLValueUnboxed = compileLValueUnboxed,
	compileLValueUseUnboxed = compileLValueUseUnboxed,
})
