--!strict
--!optimize 2
--!native
--[[
Luau 0.750 bytecode compiler lowering Ouro `ParseResult` arenas or Luau source strings across optimization levels `0`–`2` (`Ouro.Compiler`).
Supports constant folding, builtin fastcalls, function inlining, compiler remarks, and in-memory `ProtoModule` emission.

```luau
local Ouro = require("./ouro")

local bytecode = assert(Ouro.Compiler.compile("return 20 + 22", { optimizationLevel = 2 }))
assert(#bytecode > 0)
```

[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling)
]]
-- Luau 0.750 Compiler.cpp port.
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local Arena = require("./Arena")
local BytecodeBuilder = require("./BytecodeBuilder")
local BytecodeDefs = require("./BytecodeDefs")
local CallerError = require("./CallerError")
local CompileParser = require("./CompileParser")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerExpr = require("./CompilerExpr")
local CompilerFolding = require("./CompilerFolding")
local CompileSyntax = require("./CompileSyntax")
local Diagnostics = require("./Diagnostics")
local Profiles = require("../Profiles")
local Suggest = require("./Suggest")
local PublicTypes = require("../Types")

CallerError.registerSource()

local AK, OP, Types, ProtoFlags, CompilerFlags =
	Arena.Kinds, BytecodeDefs.Opcodes, BytecodeDefs.Types, BytecodeDefs.ProtoFlags, BytecodeDefs.CompilerFlags
local CT, TERM_K = CompilerBuiltins.ConstantType, CompilerFolding.TERM_K
local bcbEmitABC, bcbEmitABCAux, bcbEmitAD, bcbEmitAux, bcbEmitLabel =
	BytecodeBuilder.emitABC,
	BytecodeBuilder.emitABCAux,
	BytecodeBuilder.emitAD,
	BytecodeBuilder.emitAux,
	BytecodeBuilder.emitLabel
local bcbAddConstNum, bcbAddConstStr = BytecodeBuilder.addConstantNumber, BytecodeBuilder.addConstantString
local TABLE_HASH, FREEZE_HASH = BytecodeBuilder.getStringHash("table"), BytecodeBuilder.getStringHash("freeze")
const kMaxReg = 255
const kMaxUpval = 200
const kMaxLocal = 200
const kMaxInsn = 1_000_000_000
const kInvalidReg = 255
const kDefaultAllocPc = 0xffffffff
const kInvalidUpval = -1
const LV_LOC = 1
const LV_IDXN = 4
const LV_IDXE = 6
local ReturnKind = { None = 0, Expression = 1, Parameter = 2, Local = 3, Unknown = 4 }
local CONST_LIM = "Exceeded constant limit; simplify the code to compile"
local JUMP_LIM = "Exceeded jump distance limit; simplify the code to compile"

-- CompileSyntax node kind constants (for constant folding)
const ExprGroup = 1
const ExprLocal = 6
const ExprCall = 9
const ExprTableCall = 11
const ExprFunction = 14
const ExprTypeAssertion = 16
const ExprBinaryAdd = 23
const ExprBinaryAnd = 37
const StatBlock = 39
const StatIf = 40
const StatWhile = 41
const StatRepeat = 42
const StatBreak = 43
const StatContinue = 44
const StatReturn = 45
const StatExpr = 46
const StatLocal = 47
const StatFor = 48
const StatForIn = 49
const StatAssign = 50
const StatFunction = 51
const StatLocalFunction = 52
const StatTypeAlias = 53
const StatTypeFunction = 54
const StatCompoundAdd = 55
const StatCompoundConcat = 62
const StatClass = 63
const StatError = 79
const StatDeclare = 80

local BIN_ARITH, BIN_ARITHK = CompilerExpr.BIN_ARITH, CompilerExpr.BIN_ARITHK
local unrollConcats, isExprMultRet = CompilerExpr.unrollConcats, CompilerExpr.isExprMultRet
local compileConditionValue, compileExpr = CompilerExpr.compileConditionValue, CompilerExpr.compileExpr
local compileExprAutoTemp, compileExprAuto = CompilerExpr.compileExprAutoTemp, CompilerExpr.compileExprAuto
local compileExprSide, compileExprTempN = CompilerExpr.compileExprSide, CompilerExpr.compileExprTempN
local compileExprListTemp, compileExprTempMultRet =
	CompilerExpr.compileExprListTemp, CompilerExpr.compileExprTempMultRet
local compileExprTempTop, compileExprCall = CompilerExpr.compileExprTempTop, CompilerExpr.compileExprCall
local compileExprFunction, compileLValueUnboxed = CompilerExpr.compileExprFunction, CompilerExpr.compileLValueUnboxed
local compileLValueUseUnboxed = CompilerExpr.compileLValueUseUnboxed

--- @ignore
type CompileOptions = PublicTypes.CompileOptions
--- @ignore
type CompileProtoOptions = PublicTypes.CompileProtoOptions
--- @ignore
type CompileResult = PublicTypes.CompileResult
--- @ignore
type Ctx = CompilerExpr.CompilerCtx

local activeCtx: Ctx? = nil
local activeCtxOwner: thread? = nil
local cNodes: { vector }, cLocs: { vector }, cLists: { number }
local cStrings: { string }, cBc: any
local cCT: { [number]: number }, cCV: { [number]: any }, cLA: { [number]: boolean }, cLR: { [number]: number }
local cLName: { number }, cLDepth: { number }, cLFlags: { number }, cLLoc: { vector }
local cFuncRecs: { CompileSyntax.FunctionRecord }, cAliases: { CompileSyntax.AliasRecord }, cClasses: { CompileSyntax.ClassRecord }
local function setActiveCtx(ctx: Ctx?)
	activeCtx = ctx
	activeCtxOwner = if ctx ~= nil then coroutine.running() else nil
	CompilerExpr.setActiveCtx(ctx)
	if ctx ~= nil then
		cNodes, cLocs, cLists = ctx.nodes, ctx.locs, ctx.lists
		cStrings, cBc = ctx.strings, ctx.bytecode
		cCT, cCV, cLA, cLR = ctx.constTypes, ctx.constVals, ctx.localAllocated, ctx.localReg
		cLName, cLDepth, cLFlags, cLLoc = ctx.localName, ctx.localDepth, ctx.localFlags, ctx.localLoc
		cFuncRecs, cAliases, cClasses = ctx.funcRecs, ctx.aliases, ctx.classes
	else
		local n: any = nil
		cNodes, cLocs, cLists, cStrings, cBc = n, n, n, n, n
		cCT, cCV, cLA, cLR, cLName, cLDepth, cLFlags, cLLoc = n, n, n, n, n, n, n, n
		cFuncRecs, cAliases, cClasses = n, n, n
	end
end
local upstreamPF: any, studioPF: any, defUpstreamF: any, defStudioF: any = nil, nil, nil, nil
local ParserMod: any, CompilerTypesMod: any, CompilerClassMod: any, CompilerInlineMod: any = nil, nil, nil, nil
local cachedModelCost: any, cachedTryInline: any, cachedVisitLocal: any, cachedUnrollFor: any = nil, nil, nil, nil
local EMPTY_NUM_MAP: any, EMPTY_BOOL_MAP: any = table.freeze({}), table.freeze({})
local EMPTY_UPVALS: { number } = table.freeze({} :: { number })
local function mkExports(): any
	local e = { exportedClasses = {}, exportedFunctions = {}, exportedVariables = {}, exportedTableCid = -1 }
	e.hasExports, e.hasTypeExports, e.hasModuleReturn = false, false, false
	return e
end
local EMPTY_EXPORTS: any = table.freeze({
	exportedClasses = EMPTY_NUM_MAP,
	exportedFunctions = EMPTY_BOOL_MAP,
	exportedVariables = EMPTY_UPVALS,
	exportedTableCid = -1,
	hasExports = false,
	hasTypeExports = false,
	hasModuleReturn = false,
})
local getCompilerClass: () -> any
local loadCompilerInline: () -> any
local compileStat: (Ctx, number) -> ()

local function copyInto(dst: { [string]: any }, src: any?)
	if src then
		for k, v in src :: { [string]: any } do
			dst[k] = v
		end
	end
end
local function getCompilerTypes(): any
	if CompilerTypesMod == nil then
		local mod = require("./CompilerTypes")
		CompilerTypesMod, cachedModelCost = mod, mod.modelCost
	end
	return CompilerTypesMod
end
local function emitJump(op: number, a: number): number
	local l = bcbEmitLabel(cBc)
	bcbEmitAD(cBc, op, a, 0)
	return l
end
local function emitABCAux(op: number, a: number, b: number, c: number, aux: number)
	bcbEmitABCAux(cBc, op, a, b, c, aux)
end
local function popPool(pool: { any }): any
	local n = #pool
	if n > 0 then
		local v = pool[n]
		pool[n] = nil
		return v
	end
	return {}
end
local function pushPool(pool: { any }, v: any)
	table.clear(v)
	pool[#pool + 1] = v
end
local findLineIdx = Diagnostics.findLine
local function getLine0(ctx: Ctx, off: number): number
	if off >= ctx.lastLineStart and off < ctx.lastLineEnd then
		return ctx.lastLineNum - 1
	end
	local starts, idx = ctx.lineStarts, ctx.lastLineIdx
	local n, newIdx = #starts, 1
	if off >= ctx.lastLineEnd and idx + 1 <= n and (idx + 1 == n or off < starts[idx + 2]) then
		newIdx = idx + 1
	elseif off < ctx.lastLineStart and idx > 1 and off >= starts[idx - 1] then
		newIdx = idx - 1
	else
		local aft = off >= ctx.lastLineEnd
		newIdx = findLineIdx(starts, if aft then idx + 2 else 1, if aft then n else idx - 1, off)
	end
	ctx.lastLineIdx, ctx.lastLineStart, ctx.lastLineEnd, ctx.lastLineNum =
		newIdx, starts[newIdx], if newIdx < n then starts[newIdx + 1] else math.huge, newIdx
	return newIdx - 1
end
local function raiseCompileError(ctx: Ctx, off: number, fin: number, msg: string): never
	error({ compileError = true, line = getLine0(ctx, off) + 1, start = off, finish = fin, message = msg }, 0)
end
local function raiseErrNode(ctx: Ctx, id: number, msg: string): never
	local loc = cLocs[id]
	return raiseCompileError(ctx, if loc then loc.x else 0, if loc then loc.y else 0, msg)
end
local function errOutOf(ctx: Ctx, s: number, f: number, kind: string, what: any, lim: number): never
	local fmt = "Out of %s registers when trying to allocate %s: exceeded limit %d"
	return raiseCompileError(ctx, s, f, string.format(fmt, kind, tostring(what), lim))
end
local function isExportsEmpty(ctx: Ctx): boolean
	local ex = ctx.exports
	return not ex.hasExports
		and next(ex.exportedClasses) == nil
		and next(ex.exportedFunctions) == nil
		and #ex.exportedVariables == 0
end
local function getLocalReg(_ctx: Ctx, lid: number): number
	return if cLA[lid] then cLR[lid] else -1
end
local function getUpval(ctx: Ctx, lid: number): number
	local existing = ctx.upvalMap[lid]
	if existing ~= nil then
		return existing
	end
	local uid = #ctx.upvals
	if uid >= kMaxUpval then
		local ll = cLLoc[lid]
		errOutOf(ctx, ll.x, ll.y, "upvalue", cStrings[cLName[lid]], kMaxUpval)
	end
	if ctx.vars.written[lid] then
		ctx.localCaptured[lid] = true
		if cLA[lid] then
			ctx.regCaptured[cLR[lid]] = true
		end
	end
	ctx.upvals[uid + 1], ctx.upvalMap[lid] = lid, uid
	return uid
end
local function atTopLevel(ctx: Ctx): boolean
	local fn = ctx.currentFunctionRec
	return fn ~= nil and fn.functionDepth == 0 and ctx.blockDepth == 0 and ctx.loopDepth == 0
end
local function checkExportedLocal(ctx: Ctx, lid: number, s: number, f: number)
	local lf = cLFlags[lid]
	if lf ~= nil and bit32.btest(lf, 2) and not atTopLevel(ctx) then
		raiseCompileError(ctx, s, f, "'export' may only be applied to top-level statements")
	end
end
local function allocReg(ctx: Ctx, id: number, count: number): number
	local top = ctx.regTop
	if top + count > kMaxReg then
		local fmt = "Out of registers when trying to allocate %d registers: exceeded limit %d"
		raiseErrNode(ctx, id, string.format(fmt, count, kMaxReg))
	end
	ctx.regTop = top + count
	ctx.stackSize = math.max(ctx.stackSize, top + count)
	return top
end
local function pushLocal(ctx: Ctx, lid: number, reg: number, allocpc: number)
	if ctx.activeLocals >= kMaxLocal then
		local ll = cLLoc[lid]
		errOutOf(ctx, ll.x, ll.y, "local", cStrings[cLName[lid]], kMaxLocal)
	end
	local stackIdx = #ctx.localStack + 1
	ctx.localStack[stackIdx], ctx.activeLocals, cLR[lid], cLA[lid] = lid, ctx.activeLocals + 1, reg, true
	if ctx.recordDebug then
		local dpc = cBc.insnCount
		ctx.localDebugPc[lid], ctx.localAllocPc[lid] = dpc, if allocpc == kDefaultAllocPc then dpc else allocpc
	end
	local cap, bo, vars = ctx.localCaptured[lid] == true, ctx.curBlockOwner, ctx.vars
	ctx.regCaptured[reg], ctx.localUses[reg] = cap, (ctx.localUses[reg] or 0) + 1
	if bo ~= 0 and ctx.optimizationLevel ~= 0 and not cap and vars.owner[lid] == bo and not vars.nonLexicalUse[lid] then
		local lu, lc = vars.lastUsed[lid], ctx.blockLiveCount + 1
		local lf = if lu == 0 then -1 else cLocs[lu].y
		ctx.blockLiveCount, ctx.blockLiveLocalIds[lc], ctx.blockLiveStackIdx[lc], ctx.blockLiveFinishes[lc] =
			lc, lid, stackIdx, lf
		ctx.curBlockMinFinish = math.min(ctx.curBlockMinFinish, lf)
	end
end
local function recDbgLoc(ctx: Ctx, lid: number, reg: number, dpc: number, apc: number, isArg: boolean, epc: number)
	if ctx.debugLevel >= 2 then
		cBc:pushDebugLocal(cStrings[cLName[lid]], reg, dpc, epc)
	end
	if ctx.typeInfoLevel >= 1 and not isArg then
		cBc:pushLocalTypeInfo(ctx.localTypes[lid] or Types.LBC_TYPE_ANY, reg, apc, epc)
	end
end
local function releaseLocal(ctx: Ctx, lid: number, reg: number): boolean
	cLA[lid], ctx.activeLocals, ctx.regCaptured[reg] = false, ctx.activeLocals - 1, false
	local uses = (ctx.localUses[reg] or 1) - 1
	ctx.localUses[reg] = uses
	return uses == 0
end
local function tryReuseLocalReg(ctx: Ctx, lid: number): (boolean, number)
	local fl = ctx.freeList
	local fc = #fl
	if fc == 0 or bit32.btest(cLFlags[lid], 2) or ctx.vars.owner[lid] == nil or ctx.localCaptured[lid] then
		return false, 0
	end
	local e = fl[fc]
	fl[fc] = nil
	if ctx.recordDebug then
		recDbgLoc(ctx, e[2], e[1], e[3], e[4], e[5], cBc.insnCount)
	end
	return true, e[1]
end
local function areLocalsCaptured(ctx: Ctx, start: number): boolean
	local ls, lc = ctx.localStack, ctx.localCaptured
	for i = start + 1, #ls do
		if lc[ls[i]] then
			return true
		end
	end
	return false
end
local function closeLocals(ctx: Ctx, start: number)
	local ls, lc, cap = ctx.localStack, ctx.localCaptured, 255
	for i = start + 1, #ls do
		local lid = ls[i]
		cap = if lc[lid] and cLR[lid] < cap then cLR[lid] else cap
	end
	if cap < 255 then
		bcbEmitABC(cBc, OP.LOP_CLOSEUPVALS, cap, 0, 0)
	end
end
local function popLocals(ctx: Ctx, start: number)
	local ls = ctx.localStack
	local n = #ls
	if n <= start then
		return
	end
	local rec, lre, ldp, lap = ctx.recordDebug, ctx.localReused, ctx.localDebugPc, ctx.localAllocPc
	local ac, fl, dpc = ctx.argCount, ctx.freeList, if rec then cBc.insnCount else 0
	for i = start + 1, n do
		local lid = ls[i]
		if lre[lid] then
			local reg = cLR[lid]
			for idx = 1, #fl do
				if fl[idx][1] == reg then
					local e = table.remove(fl, idx) :: { any }
					if rec then
						recDbgLoc(ctx, e[2], reg, e[3], e[4], e[5], dpc)
					end
					break
				end
			end
			cLA[lid], lre[lid] = false, false
		elseif cLA[lid] then
			local reg = cLR[lid]
			releaseLocal(ctx, lid, reg)
			if rec then
				recDbgLoc(ctx, lid, reg, ldp[lid], lap[lid], (i - 1) < ac, dpc)
			end
		end
	end
	for i = n, start + 1, -1 do
		ls[i] = nil
	end
end
local function closeAndPop(ctx: Ctx, start: number)
	closeLocals(ctx, start)
	popLocals(ctx, start)
end
local function enterBlockLive(ctx: Ctx, blkId: number): (number, number, number, number)
	local po, pb, plc, pmf = ctx.curBlockOwner, ctx.curBlockBase, ctx.blockLiveCount, ctx.curBlockMinFinish
	ctx.curBlockOwner, ctx.curBlockBase, ctx.curBlockMinFinish = blkId, plc, math.huge
	return po, pb, plc, pmf
end
local function leaveBlockLive(ctx: Ctx, po: number, pb: number, plc: number, pmf: number)
	ctx.blockLiveCount, ctx.curBlockOwner, ctx.curBlockBase, ctx.curBlockMinFinish = plc, po, pb, pmf
end
local function popStatLocals(ctx: Ctx, beforeStatId: number)
	if ctx.optimizationLevel == 0 or ctx.blockLiveCount <= ctx.curBlockBase then
		return
	end
	local statStart = cLocs[beforeStatId].x
	if statStart <= ctx.curBlockMinFinish then
		return
	end
	local base, liveCount = ctx.curBlockBase, ctx.blockLiveCount
	local lids, lsi, lfin = ctx.blockLiveLocalIds, ctx.blockLiveStackIdx, ctx.blockLiveFinishes
	local lre, lcap, ldp, lap, fl = ctx.localReused, ctx.localCaptured, ctx.localDebugPc, ctx.localAllocPc, ctx.freeList
	local ac, rec, wi, nmin = ctx.argCount, ctx.recordDebug, base, math.huge
	for i = base + 1, liveCount do
		local lid = lids[i]
		if not cLA[lid] or lre[lid] or lcap[lid] then
			continue
		end
		local lf = lfin[i]
		if statStart > lf then
			local reg, isArg = cLR[lid], (lsi[i] - 1) < ac
			if releaseLocal(ctx, lid, reg) then
				local idx = #fl
				while idx >= 1 and fl[idx][1] >= reg do
					idx -= 1
				end
				table.insert(fl, idx + 1, { reg, lid, ldp[lid], lap[lid], isArg } :: { any })
				lre[lid] = true
			elseif rec then
				recDbgLoc(ctx, lid, reg, ldp[lid], lap[lid], isArg, cBc.insnCount)
			end
		else
			wi += 1
			if wi ~= i then
				lids[wi], lsi[wi], lfin[wi] = lid, lsi[i], lf
			end
			nmin = math.min(nmin, lf)
		end
	end
	ctx.blockLiveCount, ctx.curBlockMinFinish = wi, nmin
end
local function setDebugLineOffset(ctx: Ctx, off: number)
	if ctx.debugLevel >= 1 then
		local inRng = off >= ctx.lastLineStart and off < ctx.lastLineEnd
		cBc.debugLine = if inRng then ctx.lastLineNum else getLine0(ctx, off) + 1
	end
end
local function setDebugLineStart(ctx: Ctx, id: number)
	if ctx.debugLevel >= 1 and id ~= 0 then
		local loc = cLocs[id]
		if loc then
			cBc.debugLine = loc.z + 1
		end
	end
end
local function setDebugLineFinish(ctx: Ctx, id: number)
	if ctx.debugLevel >= 1 and id ~= 0 then
		local loc = cLocs[id]
		if loc then
			setDebugLineOffset(ctx, loc.y)
		end
	end
end
local function getExprLocal(ctx: Ctx, id: number): number
	local k = cNodes[id].x
	if k == ExprLocal then
		return id
	end
	return if k == ExprGroup or k == ExprTypeAssertion
		then CompilerFolding.unwrapExprOfType(ctx.tree, id, ExprLocal)
		else 0
end
local function getExprLocalReg(ctx: Ctx, id: number): number
	local eid = getExprLocal(ctx, id)
	if eid == 0 then
		return -1
	end
	local lid = cNodes[eid].y
	return if cLA[lid] then cLR[lid] else -1
end
local function hintTempType(ctx: Ctx, eid: number, reg: number, expTy: number, len: number, nonLoc: boolean)
	local ty = ctx.exprTypes[eid]
	if ty ~= nil and ty ~= expTy and (not nonLoc or getExprLocal(ctx, eid) == 0) then
		local pc = cBc.insnCount
		cBc:pushLocalTypeInfo(ty, reg, pc - len, pc)
	end
end
local function patchJump(ctx: Ctx, id: number, label: number, target: number)
	if not cBc:patchJumpD(label, target) then
		raiseErrNode(ctx, id, JUMP_LIM)
	end
end
local function patchJumps(ctx: Ctx, id: number, labels: { number }, target: number)
	for i = 1, #labels do
		patchJump(ctx, id, labels[i], target)
	end
end
local function pushLoopFrame(ctx: Ctx): (number, number, number)
	local ol, oj, ld = #ctx.localStack, ctx.loopJumpCount, ctx.loopDepth + 1
	ctx.loopDepth, ctx.hasLoops = ld, true
	ctx.loopLocalOffsets[ld], ctx.loopLocalOffsetsContinue[ld], ctx.loopContinueUsed[ld] = ol, ol, 0
	return ol, oj, ld
end
local function patchLoopJumps(ctx: Ctx, id: number, oj: number, endL: number, contL: number)
	local types, labels = ctx.loopJumpTypes, ctx.loopJumpLabels
	for i = oj + 1, ctx.loopJumpCount do
		if types[i] == 0 then
			patchJump(ctx, id, labels[i], endL)
		elseif contL >= 0 then
			patchJump(ctx, id, labels[i], contL)
		end
	end
	ctx.loopJumpCount = oj
end
local function endLoop(ctx: Ctx, sid: number, oj: number, endL: number, contL: number, ld: number, oldTop: number)
	patchLoopJumps(ctx, sid, oj, endL, contL)
	ctx.loopDepth, ctx.regTop = ld - 1, oldTop
end
local function checkConstantNode(ctx: Ctx, cid: number, id: number)
	if cid < 0 then
		raiseErrNode(ctx, id, CONST_LIM)
	end
end
local function isConstant(_ctx: Ctx, id: number): boolean
	local ct = cCT[id]
	return ct ~= nil and ct ~= CT.Unknown
end
local function getConstantIndex(ctx: Ctx, id: number, ctOvr: number?, cvOvr: any?): number
	local ct = if ctOvr ~= nil then ctOvr else (cCT[id] or CT.Unknown)
	if ct == CT.Unknown then
		return -1
	end
	local cv, cid = if ctOvr ~= nil then cvOvr else cCV[id], -1
	if ct == CT.Nil then
		cid = cBc:addConstantNil()
	elseif ct == CT.Boolean then
		cid = cBc:addConstantBoolean(cv == true)
	elseif ct == CT.Number then
		cid = bcbAddConstNum(cBc, cv :: number)
	elseif ct == CT.Vectorf or ct == CT.Vectord then
		local v = cv :: { number }
		local fn = if ct == CT.Vectorf then cBc.addConstantVectorf else cBc.addConstantVectord
		cid = fn(cBc, v[1], v[2], v[3], v[4] or 0)
	elseif ct == CT.String then
		cid = bcbAddConstStr(cBc, (cv :: string?) or "")
	else
		error("Unexpected constant type")
	end
	checkConstantNode(ctx, cid, id)
	return cid
end
local function emitLoadK(_ctx: Ctx, target: number, cid: number)
	if cid < 32768 then
		bcbEmitAD(cBc, OP.LOP_LOADK, target, cid)
	else
		bcbEmitAD(cBc, OP.LOP_LOADKX, target, 0)
		bcbEmitAux(cBc, cid)
	end
end

-- Module exports
local function ensureExportTable(ctx: Ctx, id: number)
	ctx.exports.hasExports = true
	if cLA[ctx.exportTableLocalId] then
		return
	end
	local reg, cid = allocReg(ctx, id, 1), ctx.exports.exportedTableCid
	if ctx.flags.LuauOptimizeExportTable and cid >= 0 and cid < 32768 then
		bcbEmitAD(cBc, OP.LOP_DUPTABLE, reg, cid)
	else
		emitABCAux(OP.LOP_NEWTABLE, reg, 0, 0, 0)
	end
	pushLocal(ctx, ctx.exportTableLocalId, reg, kDefaultAllocPc)
end
local function getExportTableReg(ctx: Ctx, id: number): number
	if cLA[ctx.exportTableLocalId] then
		return cLR[ctx.exportTableLocalId]
	end
	local r = allocReg(ctx, id, 1)
	bcbEmitABC(cBc, OP.LOP_GETUPVAL, r, getUpval(ctx, ctx.exportTableLocalId), 0)
	return r
end
local function emitExportSet(ctx: Ctx, srcReg: number, tblReg: number, lid: number, errId: number?)
	local sym = cLName[lid]
	local name = cStrings[sym]
	local cid = bcbAddConstStr(cBc, name)
	if cid < 0 then
		if errId then
			raiseErrNode(ctx, errId, CONST_LIM)
		end
		local ll = cLLoc[lid]
		raiseCompileError(ctx, ll.x, ll.y, CONST_LIM)
	end
	local h = ctx.symbolHashes[sym] or BytecodeBuilder.getStringHash(name)
	ctx.symbolHashes[sym] = h
	emitABCAux(OP.LOP_SETTABLEKS, srcReg, tblReg, h, cid)
end
local function compileExportTable(ctx: Ctx)
	local locId, tblReg = ctx.currentFunctionId, 0
	if not isExportsEmpty(ctx) then
		ensureExportTable(ctx, locId)
		tblReg = cLR[ctx.exportTableLocalId]
		if ctx.flagDebugClasses then
			for clid, creg in ctx.exports.exportedClasses do
				emitExportSet(ctx, creg, tblReg, clid, locId)
			end
		end
		if ctx.flags.LuauOptimizeExportTable then
			for flid in ctx.exports.exportedFunctions do
				emitExportSet(ctx, getLocalReg(ctx, flid), tblReg, flid)
			end
		end
	else
		tblReg = allocReg(ctx, locId, 1)
		emitABCAux(OP.LOP_NEWTABLE, tblReg, 0, 0, 0)
	end
	local fReg, fCid, tCid = allocReg(ctx, locId, 2), bcbAddConstStr(cBc, "freeze"), bcbAddConstStr(cBc, "table")
	checkConstantNode(ctx, fCid, locId)
	checkConstantNode(ctx, tCid, locId)
	if not CompilerExpr.tryEmitImport(ctx, fReg, tCid, fCid) then
		emitABCAux(OP.LOP_GETGLOBAL, fReg, 0, TABLE_HASH, tCid)
		emitABCAux(OP.LOP_GETTABLEKS, fReg, fReg, FREEZE_HASH, fCid)
	end
	bcbEmitABC(cBc, OP.LOP_MOVE, fReg + 1, tblReg, 0)
	bcbEmitABC(cBc, OP.LOP_CALL, fReg, 2, 2)
	closeLocals(ctx, 0)
	bcbEmitABC(cBc, OP.LOP_RETURN, fReg, 2, 0)
end

-- Statements
local function compileBlockBody(ctx: Ctx, blkId: number, tc: any): boolean
	local bodyList = cNodes[blkId].y
	local bcCount = cLists[bodyList]
	local term, po, pb, plc, pmf = false, enterBlockLive(ctx, blkId)
	for i = 1, bcCount do
		local sid = cLists[bodyList + i]
		popStatLocals(ctx, sid)
		compileStat(ctx, sid)
		if TERM_K[cNodes[sid].x] and CompilerFolding.alwaysTerminates(ctx.tree, cCT, cCV, sid, tc) then
			term = true
			break
		end
	end
	leaveBlockLive(ctx, po, pb, plc, pmf)
	return term
end
local function singleStatKind(id: number, want: number): number
	local d = cNodes[id]
	local k = d.x
	if k == want then
		return id
	elseif k == StatBlock then
		local body = d.y
		if cLists[body] == 1 and cNodes[cLists[body + 1]].x == want then
			return cLists[body + 1]
		end
	end
	return 0
end
local function emitIfElseTail(ctx: Ctx, sid: number, elseBody: number, thenTerm: boolean, ej: any)
	local isL = type(ej) == "table"
	local hasE = elseBody ~= 0 and (not isL or #(ej :: { number }) > 0)
	local thenL, tgt = if hasE and not thenTerm then emitJump(OP.LOP_JUMP, 0) else -1, bcbEmitLabel(cBc)
	if hasE then
		compileStat(ctx, elseBody)
	end
	if isL then
		patchJumps(ctx, sid, ej, tgt)
	else
		patchJump(ctx, sid, ej, tgt)
	end
	if thenL >= 0 then
		patchJump(ctx, sid, thenL, bcbEmitLabel(cBc))
	end
end
local function compileStatIf(ctx: Ctx, sid: number, d: vector)
	local cond, thenBody = d.y, d.z
	local d2 = cNodes[sid + 1]
	local elseBody, condLoc = d2.x, d2.y
	local cd = cNodes[cond]
	local isAndF = cd.x == ExprBinaryAnd and CompilerFolding.isConstantFalse(cCT, cCV, cd.z)
	if isAndF or CompilerFolding.isConstantFalse(cCT, cCV, cond) then
		if isAndF then
			compileExprSide(ctx, cd.y)
		end
		if elseBody ~= 0 then
			compileStat(ctx, elseBody)
		end
		return
	end
	local tc = if #ctx.inlineFrames == 0 and ctx.trialDepth == 0 then ctx.alwaysTermCache else nil
	if ctx.flagExpIfLocal and condLoc ~= 0 then
		local thenTerm = CompilerFolding.alwaysTerminates(ctx.tree, cCT, cCV, thenBody, tc)
		local skipE, oldL, oldTop = CompilerFolding.isConstantTrue(cCT, cCV, cond), #ctx.localStack, ctx.regTop
		local reg, apc = allocReg(ctx, sid, 1), cBc.insnCount
		compileExpr(ctx, cond, reg, true)
		pushLocal(ctx, condLoc, reg, apc)
		local ej = if skipE then 0 else emitJump(OP.LOP_JUMPIFNOT, reg)
		compileStat(ctx, thenBody)
		if not thenTerm then
			closeLocals(ctx, oldL)
		end
		popLocals(ctx, oldL)
		ctx.regTop = oldTop
		if not skipE then
			emitIfElseTail(ctx, sid, elseBody, thenTerm, ej)
		end
		return
	end
	if elseBody == 0 and ctx.loopDepth > 0 then
		local ld = ctx.loopDepth
		local isBrk = singleStatKind(thenBody, StatBreak) ~= 0 and not areLocalsCaptured(ctx, ctx.loopLocalOffsets[ld])
		local contId = if not isBrk and cNodes[thenBody].x == StatBlock
			then singleStatKind(thenBody, StatContinue)
			else 0
		if isBrk or (contId ~= 0 and not areLocalsCaptured(ctx, ctx.loopLocalOffsetsContinue[ld])) then
			ctx.loopContinueUsed[ld] = if not isBrk and ctx.loopContinueUsed[ld] == 0
				then contId
				else ctx.loopContinueUsed[ld]
			local jl, jt = popPool(ctx.jumpListPool), if isBrk then 0 else 1
			compileConditionValue(ctx, cond, nil, jl, true)
			for i = 1, #jl do
				local lj = ctx.loopJumpCount + 1
				ctx.loopJumpCount, ctx.loopJumpTypes[lj], ctx.loopJumpLabels[lj] = lj, jt, jl[i]
			end
			pushPool(ctx.jumpListPool, jl)
			return
		end
	end
	local ej = popPool(ctx.jumpListPool)
	compileConditionValue(ctx, cond, nil, ej, false)
	compileStat(ctx, thenBody)
	local thenTerm = elseBody ~= 0 and #ej > 0 and CompilerFolding.alwaysTerminates(ctx.tree, cCT, cCV, thenBody, tc)
	emitIfElseTail(ctx, sid, elseBody, thenTerm, ej)
	pushPool(ctx.jumpListPool, ej)
end
local function compileStatWhile(ctx: Ctx, sid: number, d: vector)
	local cond, body = d.y, d.z
	if CompilerFolding.isConstantFalse(cCT, cCV, cond) then
		return
	end
	local condLoc = cNodes[sid + 1].x
	local oldTop, oldL, oldJ, ld = ctx.regTop, pushLoopFrame(ctx)
	local isWL = ctx.flagExpWhileLocal and condLoc ~= 0
	local loopL, exitJ, ej: any = 0, -1, nil
	if isWL then
		local reg, apc = allocReg(ctx, sid, 1), cBc.insnCount
		loopL = bcbEmitLabel(cBc)
		compileExpr(ctx, cond, reg, true)
		pushLocal(ctx, condLoc, reg, apc)
		exitJ = emitJump(OP.LOP_JUMPIFNOT, reg)
	else
		loopL, ej = bcbEmitLabel(cBc), popPool(ctx.jumpListPool)
		compileConditionValue(ctx, cond, nil, ej, false)
	end
	compileStat(ctx, body)
	if isWL then
		closeAndPop(ctx, oldL)
	end
	setDebugLineStart(ctx, cond)
	local contL, endL = emitJump(OP.LOP_JUMPBACK, 0), bcbEmitLabel(cBc)
	patchJump(ctx, sid, contL, loopL)
	if isWL then
		patchJump(ctx, sid, exitJ, endL)
	else
		patchJumps(ctx, sid, ej, endL)
		pushPool(ctx.jumpListPool, ej)
	end
	endLoop(ctx, sid, oldJ, endL, contL, ld, oldTop)
end
local function validateContinueUntil(ctx: Ctx, contId: number, condId: number, bodyId: number, startIdx: number)
	local bodyList = cNodes[bodyId].y
	local bcCount = cLists[bodyList]
	local defined: { [number]: boolean }, badLoc = {}, 0
	for i = startIdx + 1, bcCount do
		local sid = cLists[bodyList + i]
		local sd = cNodes[sid]
		local stk = sd.x
		if stk == StatLocal then
			local vl = sd.y
			for j = 1, cLists[vl] do
				defined[cLists[vl + j]] = true
			end
		elseif stk == StatLocalFunction then
			defined[sd.y] = true
		elseif stk == StatClass then
			local cls = cClasses[sd.y]
			if cls.declModifier ~= 0 then
				defined[cls.localName] = true
			end
		end
	end
	CompilerBuiltins.walkAst(ctx.tree, condId, function(id, k)
		if k == ExprLocal then
			local nd = cNodes[id]
			if nd.z == 0 and defined[nd.y] then
				badLoc = nd.y
				return true
			end
			return false
		elseif k == ExprFunction then
			local f = ctx.functions[id]
			if f then
				local fnDepth = cFuncRecs[cNodes[id].z].functionDepth
				for _, uv in f.upvals do
					if uv ~= kInvalidUpval and cLDepth[uv] == fnDepth - 1 and defined[uv] then
						badLoc = uv
						return true
					end
				end
			end
			return false
		end
		return if k == StatClass or k == StatError then false else nil
	end)
	if badLoc ~= 0 then
		local fmt =
			"Local %s used in the repeat..until condition is undefined because continue statement on line %d jumps over it"
		raiseErrNode(ctx, condId, string.format(fmt, cStrings[cLName[badLoc]], cLocs[contId].z + 1))
	end
end
local function compileStatRepeat(ctx: Ctx, sid: number, d: vector)
	local cond, body = d.y, d.z
	local oldTop, oldL, oldJ, ld = ctx.regTop, pushLoopFrame(ctx)
	local bodyList = cNodes[body].y
	local loopL, bcCount = bcbEmitLabel(cBc), cLists[bodyList]
	local contVal, condL, po, pb, plc, pmf = false, 0, enterBlockLive(ctx, body)
	for i = 1, bcCount do
		local st = cLists[bodyList + i]
		popStatLocals(ctx, st)
		compileStat(ctx, st)
		if ctx.loopContinueUsed[ld] == 0 then
			ctx.loopLocalOffsetsContinue[ld] = #ctx.localStack
		elseif not contVal then
			validateContinueUntil(ctx, ctx.loopContinueUsed[ld], cond, body, i)
			contVal, condL = true, #ctx.localStack
		end
	end
	leaveBlockLive(ctx, po, pb, plc, pmf)
	if contVal then
		setDebugLineFinish(ctx, cLists[bodyList + bcCount])
		closeAndPop(ctx, condL)
	end
	local contLabel, endL = bcbEmitLabel(cBc), 0
	setDebugLineStart(ctx, cond)
	if CompilerFolding.isConstantTrue(cCT, cCV, cond) then
		closeLocals(ctx, oldL)
		endL = bcbEmitLabel(cBc)
	else
		local sj = popPool(ctx.jumpListPool)
		compileConditionValue(ctx, cond, nil, sj, true)
		closeLocals(ctx, oldL)
		local backL, skipL = emitJump(OP.LOP_JUMPBACK, 0), bcbEmitLabel(cBc)
		closeLocals(ctx, oldL)
		endL = bcbEmitLabel(cBc)
		patchJump(ctx, sid, backL, loopL)
		patchJumps(ctx, sid, sj, skipL)
		pushPool(ctx.jumpListPool, sj)
	end
	popLocals(ctx, oldL)
	endLoop(ctx, sid, oldJ, endL, contLabel, ld, oldTop)
end
local function compileStatReturn(ctx: Ctx, sid: number, d: vector)
	local listId = d.y
	local lc = cLists[listId]
	if lc >= 255 then
		local loc = cLocs[sid]
		raiseCompileError(ctx, loc.x, loc.y, "Exceeded return count limit; simplify the code to compile")
	end
	local fn = ctx.currentFunctionRec
	if ctx.flags.LuauExportedTypesParticipateInScc and fn and fn.functionDepth == 0 and #ctx.inlineFrames == 0 then
		ctx.exports.hasModuleReturn = true
	end
	local oldTop, temp, consec, multRet = ctx.regTop, 0, false, false
	local reg0 = if lc > 0 then getExprLocalReg(ctx, cLists[listId + 1]) else -1
	if reg0 >= 0 then
		temp, consec = reg0, true
		local prefix = 1
		for i = 1, lc - 1 do
			if getExprLocalReg(ctx, cLists[listId + 1 + i]) ~= temp + i then
				consec, prefix = false, i
				break
			end
		end
		if not consec and temp + prefix == ctx.regTop then
			local tail: { number }, allLoc = table.create(lc - prefix, 0), true
			for i = prefix, lc - 1 do
				local r = getExprLocalReg(ctx, cLists[listId + 1 + i])
				if r == -1 then
					allLoc = false
					break
				end
				tail[i - prefix + 1] = r
			end
			if allLoc then
				allocReg(ctx, sid, lc - prefix)
				for i = 1, lc - prefix do
					bcbEmitABC(cBc, OP.LOP_MOVE, temp + prefix - 1 + i, tail[i], 0)
				end
				consec = true
			end
		end
	end
	if not consec and lc == 1 and not isExprMultRet(ctx, cLists[listId + 1]) then
		temp = compileExprAutoTemp(ctx, cLists[listId + 1], allocReg(ctx, sid, 1))
	elseif not consec and lc > 0 then
		temp = allocReg(ctx, sid, lc)
		for i = 0, lc - 2 do
			compileExprTempTop(ctx, cLists[listId + 1 + i], temp + i)
		end
		multRet = compileExprTempMultRet(ctx, cLists[listId + lc], temp + lc - 1)
	end
	closeLocals(ctx, 0)
	ctx.hasMultiRet = ctx.hasMultiRet or multRet
	bcbEmitABC(cBc, OP.LOP_RETURN, temp, if multRet then 0 else lc + 1, 0)
	ctx.regTop = oldTop
end
local function compileStatLocal(ctx: Ctx, sid: number, d: vector)
	local varsList, valsList = d.y, d.z
	local vc, ec = cLists[varsList], cLists[valsList]
	local optL, vars, fl = ctx.optimizationLevel, ctx.vars, ctx.flags
	if optL >= 1 and ec <= vc then
		local red, vconst = true, vars.constant
		local chkEx = ctx.flagExportValue and (not fl.LuauOptimizeExportTable or ctx.exports.exportedTableCid == -1)
		for i = 1, vc do
			local lid = cLists[varsList + i]
			if not vconst[lid] or (chkEx and bit32.btest(cLFlags[lid], 2)) then
				red = false
				break
			end
		end
		if red then
			return
		end
	end
	if optL >= 1 and vc == 1 and ec == 1 then
		local v0, e0 = cLists[varsList + 1], cLists[valsList + 1]
		local reId = getExprLocal(ctx, e0)
		if reId ~= 0 then
			local rlid, reg, vw = cNodes[reId].y, getExprLocalReg(ctx, reId), vars.written
			if
				reg >= 0
				and not vw[v0]
				and not vw[rlid]
				and not bit32.btest(cLFlags[v0], 2)
				and not bit32.btest(cLFlags[rlid], 2)
			then
				pushLocal(ctx, v0, reg, kDefaultAllocPc)
				return
			end
		end
		local nf = #ctx.inlineFrames
		if nf > 0 and ctx.inlineFrames[nf].resultLocal == v0 then
			local tgt = ctx.inlineFrames[nf].target
			compileExpr(ctx, e0, tgt, true)
			pushLocal(ctx, v0, tgt, kDefaultAllocPc)
			return
		end
		local reused, tgt = tryReuseLocalReg(ctx, v0)
		if reused then
			local apc = cBc.insnCount
			compileExpr(ctx, e0, tgt, true)
			pushLocal(ctx, v0, tgt, apc)
			return
		end
	end
	local regs, apc, vconst = allocReg(ctx, sid, vc), cBc.insnCount, vars.constant
	compileExprListTemp(ctx, valsList, regs, vc, true)
	local optEx = not fl.LuauOptimizeExportTable or ctx.exports.exportedTableCid == -1
	for i = 1, vc do
		local lid = cLists[varsList + i]
		if ctx.flagExportValue and bit32.btest(cLFlags[lid], 2) and (optEx or not vconst[lid]) then
			ensureExportTable(ctx, sid)
			emitExportSet(ctx, regs + i - 1, getExportTableReg(ctx, sid), lid)
		else
			pushLocal(ctx, lid, regs + i - 1, apc)
		end
	end
end
local function compileStatFor(ctx: Ctx, sid: number, d: vector)
	local varLid, fromExpr = d.y, d.z
	local d2 = cNodes[sid + 1]
	local toExpr, stepExpr, body = d2.x, d2.y, d2.z
	local oldTop, fl = ctx.regTop, ctx.flags
	local allC = ctx.optimizationLevel >= 2 and isConstant(ctx, toExpr) and isConstant(ctx, fromExpr)
	if allC and (stepExpr == 0 or isConstant(ctx, stepExpr)) then
		local unroll = cachedUnrollFor or loadCompilerInline().tryCompileUnrolledFor
		if unroll(ctx, sid, fl.LuauCompileLoopUnrollThreshold, fl.LuauCompileLoopUnrollThresholdMaxBoost) then
			ctx.regTop = oldTop
			return
		end
	end
	local oldL, oldJ, ld = pushLoopFrame(ctx)
	local regs = allocReg(ctx, sid, 3)
	local varreg, apc = if ctx.vars.written[varLid] then allocReg(ctx, sid, 1) else regs + 2, cBc.insnCount
	compileExpr(ctx, fromExpr, regs + 2, true)
	compileExpr(ctx, toExpr, regs, true)
	if stepExpr ~= 0 then
		compileExpr(ctx, stepExpr, regs + 1, true)
	else
		bcbEmitAD(cBc, OP.LOP_LOADN, regs + 1, 1)
	end
	local forL, loopL = emitJump(OP.LOP_FORNPREP, regs), bcbEmitLabel(cBc)
	if varreg ~= regs + 2 then
		bcbEmitABC(cBc, OP.LOP_MOVE, varreg, regs + 2, 0)
	end
	pushLocal(ctx, varLid, varreg, apc)
	compileStat(ctx, body)
	closeAndPop(ctx, oldL)
	setDebugLineStart(ctx, sid)
	local contL, endL = emitJump(OP.LOP_FORNLOOP, regs), bcbEmitLabel(cBc)
	patchJump(ctx, sid, forL, endL)
	patchJump(ctx, sid, contL, loopL)
	endLoop(ctx, sid, oldJ, endL, contL, ld, oldTop)
end
local function compileStatForIn(ctx: Ctx, sid: number, d: vector)
	local varsList, valsList = d.y, d.z
	local body = cNodes[sid + 1].x
	local oldTop, oldL, oldJ, ld = ctx.regTop, pushLoopFrame(ctx)
	local vc, ec = cLists[varsList], cLists[valsList]
	local regs = allocReg(ctx, sid, 3)
	compileExprListTemp(ctx, valsList, regs, 3, true)
	local vars, apc, skipOp = allocReg(ctx, sid, math.max(vc, 2)), cBc.insnCount, OP.LOP_FORGPREP
	if ctx.optimizationLevel >= 1 and vc <= 2 then
		if ec == 1 then
			local e0 = cLists[valsList + 1]
			local ed = cNodes[e0]
			if ed.x == ExprCall or ed.x == ExprTableCall then
				local bo, bm = CompilerBuiltins.getBuiltin(ed.y, ctx.tree, ctx.globals, ctx.vars)
				if bo == nil and (bm == "ipairs" or bm == "pairs") then
					skipOp = if bm == "ipairs" then OP.LOP_FORGPREP_INEXT else OP.LOP_FORGPREP_NEXT
				end
			end
		elseif ec == 2 and not ctx.getfenvUsed and not ctx.setfenvUsed then
			local bo, bm = CompilerBuiltins.getBuiltin(cLists[valsList + 1], ctx.tree, ctx.globals, ctx.vars)
			skipOp = if bo == nil and bm == "next" then OP.LOP_FORGPREP_NEXT else skipOp
		end
	end
	local skipL, loopL = emitJump(skipOp, regs), bcbEmitLabel(cBc)
	for i = 1, vc do
		pushLocal(ctx, cLists[varsList + i], vars + i - 1, apc)
	end
	compileStat(ctx, body)
	closeAndPop(ctx, oldL)
	setDebugLineStart(ctx, sid)
	local contL = emitJump(OP.LOP_FORGLOOP, regs)
	bcbEmitAux(cBc, bit32.bor(if skipOp == OP.LOP_FORGPREP_INEXT then 0x80000000 else 0, vc))
	local endL = bcbEmitLabel(cBc)
	patchJump(ctx, sid, skipL, contL)
	patchJump(ctx, sid, contL, loopL)
	endLoop(ctx, sid, oldJ, endL, contL, ld, oldTop)
end
local function markConflict(_ctx: Ctx, _id: number, d: vector, assigned: any, conflict: any): boolean
	local lid = d.y
	if cLA[lid] and assigned[cLR[lid]] then
		conflict[cLR[lid]] = true
	end
	return false
end
local function compileStatAssign(ctx: Ctx, sid: number, d: vector)
	local oldTop = ctx.regTop
	local varsList, valsList = d.y, d.z
	local vc, ec = cLists[varsList], cLists[valsList]
	if vc == 1 and ec == 1 then
		local v0, e0 = cLists[varsList + 1], cLists[valsList + 1]
		local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, v0)
		if lk == LV_LOC then
			compileExpr(ctx, e0, lr)
		else
			local reg = compileExprAuto(ctx, e0)
			setDebugLineStart(ctx, v0)
			compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, reg, true, v0)
		end
		ctx.regTop = oldTop
		return
	end
	local pool = ctx.assignScratchPool
	local sc: any = table.remove(pool) or { lvs = {}, cRegs = {}, vRegs = {}, conflict = {}, assigned = {} }
	local lvs, cRegs, vRegs, conflict, assigned = sc.lvs, sc.cRegs, sc.vRegs, sc.conflict, sc.assigned
	table.clear(conflict)
	table.clear(assigned)
	local visitLoc = cachedVisitLocal or loadCompilerInline().visitAstLocalNode
	for i = 1, vc do
		local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, cLists[varsList + i])
		lvs[i], cRegs[i], vRegs[i] = { lk, lr, la, lkey, lst, lfi }, kInvalidReg, kInvalidReg
	end
	for i = 1, vc do
		if lvs[i][1] == LV_LOC then
			if i <= ec then
				visitLoc(ctx, cLists[valsList + i], markConflict, assigned, conflict, false)
			end
			assigned[lvs[i][2]] = true
		end
	end
	for i = 1, ec do
		if i > vc or lvs[i][1] ~= LV_LOC then
			visitLoc(ctx, cLists[valsList + i], markConflict, assigned, conflict, false)
		end
	end
	for i = 1, vc do
		local v = lvs[i]
		if v[1] >= LV_IDXN and (v[1] <= LV_IDXE or ctx.flagDebugClasses) and assigned[v[2]] then
			conflict[v[2]] = true
		end
		if v[1] == LV_IDXE and assigned[v[3]] then
			conflict[v[3]] = true
		end
	end
	for i = 1, vc do
		cRegs[i] = if lvs[i][1] == LV_LOC and conflict[lvs[i][2]] then allocReg(ctx, sid, 1) else cRegs[i]
	end
	for i = 0, math.min(vc, ec) - 1 do
		local valId, v = cLists[valsList + 1 + i], lvs[i + 1]
		if i + 1 == ec and vc > ec then
			local rest = vc - ec + 1
			local temp = allocReg(ctx, sid, rest)
			compileExprTempN(ctx, valId, temp, rest, true)
			for j = i, vc - 1 do
				vRegs[j + 1] = temp + (j - i)
			end
		elseif v[1] == LV_LOC then
			local vr = if cRegs[i + 1] == kInvalidReg then v[2] else cRegs[i + 1]
			vRegs[i + 1] = vr
			compileExpr(ctx, valId, vr)
		else
			vRegs[i + 1] = compileExprAuto(ctx, valId)
		end
	end
	for i = vc, ec - 1 do
		compileExprSide(ctx, cLists[valsList + 1 + i])
	end
	for i = 1, vc do
		local v = lvs[i]
		if v[1] ~= LV_LOC then
			setDebugLineOffset(ctx, v[5])
			compileLValueUseUnboxed(ctx, v[1], v[2], v[3], v[4], v[5], v[6], vRegs[i], true, cLists[varsList + i])
		end
	end
	for i = 1, vc do
		if lvs[i][1] == LV_LOC and vRegs[i] ~= lvs[i][2] then
			bcbEmitABC(cBc, OP.LOP_MOVE, lvs[i][2], vRegs[i], 0)
		end
	end
	table.clear(lvs)
	pool[#pool + 1] = sc
	ctx.regTop = oldTop
end
local function compileStatCompoundAssign(ctx: Ctx, sid: number, d: vector)
	local oldTop = ctx.regTop
	local k, varExpr, valExpr = d.x, d.y, d.z
	local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, varExpr)
	local target = if lk == LV_LOC then lr else allocReg(ctx, sid, 1)
	if k < StatCompoundConcat then
		local op = k - StatCompoundAdd + ExprBinaryAdd
		if lk ~= LV_LOC then
			compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, target, false, varExpr)
		end
		local rc = if cCT[valExpr] == CT.Number then bcbAddConstNum(cBc, cCV[valExpr] :: number) else -1
		if cCT[valExpr] == CT.Number then
			checkConstantNode(ctx, rc, valExpr)
		end
		if rc >= 0 and rc <= 255 then
			bcbEmitABC(cBc, BIN_ARITHK[op], target, target, rc)
		else
			local rr = compileExprAuto(ctx, valExpr)
			bcbEmitABC(cBc, BIN_ARITH[op], target, target, rr)
			if lk ~= LV_LOC then
				hintTempType(ctx, varExpr, target, Types.LBC_TYPE_NUMBER, 1, false)
			end
			hintTempType(ctx, valExpr, rr, Types.LBC_TYPE_NUMBER, 1, true)
		end
	elseif k == StatCompoundConcat then
		local args = popPool(ctx.concatPool)
		args[1] = valExpr
		unrollConcats(ctx, args)
		local argc = #args
		local regs = allocReg(ctx, sid, 1 + argc)
		compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, regs, false, varExpr)
		for i = 1, argc do
			compileExprTempTop(ctx, args[i], regs + i)
		end
		pushPool(ctx.concatPool, args)
		bcbEmitABC(cBc, OP.LOP_CONCAT, target, regs, regs + argc)
	else
		error("Unexpected compound assignment operation")
	end
	if lk ~= LV_LOC then
		compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, target, true, varExpr)
	end
	ctx.regTop = oldTop
end

function compileStat(ctx: Ctx, id: number)
	local d = cNodes[id]
	local k = d.x
	if ctx.debugLevel >= 1 then
		cBc.debugLine = cLocs[id].z + 1
	end
	if ctx.coverageLevel >= 1 and k ~= StatBlock and k ~= StatTypeAlias then
		bcbEmitABC(cBc, OP.LOP_COVERAGE, 0, 0, 0)
	end
	if k == StatLocal then
		if ctx.flagExportValue then
			local vl, loc = d.y, cLocs[id]
			for i = 1, cLists[vl] do
				checkExportedLocal(ctx, cLists[vl + i], loc.x, loc.y)
			end
		end
		compileStatLocal(ctx, id, d)
	elseif k == StatAssign then
		compileStatAssign(ctx, id, d)
	elseif k == StatExpr then
		local exprId = d.y
		local ek = cNodes[exprId].x
		if ek >= ExprCall and ek <= ExprTableCall then
			compileExprCall(ctx, exprId, ctx.regTop, 0)
		else
			compileExprSide(ctx, exprId)
		end
	elseif k == StatIf then
		compileStatIf(ctx, id, d)
	elseif k == StatReturn then
		if ctx.optimizationLevel >= 2 and #ctx.inlineFrames > 0 then
			local frame = ctx.inlineFrames[#ctx.inlineFrames]
			compileExprListTemp(ctx, d.y, frame.target, frame.targetCount, false)
			closeLocals(ctx, frame.oldLocals)
			frame.returnJumps[#frame.returnJumps + 1] = emitJump(OP.LOP_JUMP, 0)
		else
			compileStatReturn(ctx, id, d)
		end
	elseif k >= StatCompoundAdd and k <= StatCompoundConcat then
		compileStatCompoundAssign(ctx, id, d)
	elseif k == StatFor then
		compileStatFor(ctx, id, d)
	elseif k == StatForIn then
		compileStatForIn(ctx, id, d)
	elseif k == StatWhile then
		compileStatWhile(ctx, id, d)
	elseif k == StatRepeat then
		compileStatRepeat(ctx, id, d)
	elseif k == StatBlock then
		local oldTop, oldL, flEx = ctx.regTop, #ctx.localStack, ctx.flagExportValue
		ctx.blockDepth += if flEx then 1 else 0
		local tc = if #ctx.inlineFrames == 0 and ctx.trialDepth == 0 then ctx.alwaysTermCache else nil
		local term = compileBlockBody(ctx, id, tc)
		ctx.blockDepth -= if flEx then 1 else 0
		if not term then
			closeLocals(ctx, oldL)
		end
		popLocals(ctx, oldL)
		ctx.regTop = oldTop
	elseif k == StatLocalFunction then
		local nameLid, funcId = d.y, d.z
		if ctx.flagExportValue and not ctx.flags.LuauOptimizeExportTable and bit32.btest(cLFlags[nameLid], 2) then
			local loc = cLocs[id]
			checkExportedLocal(ctx, nameLid, loc.x, loc.y)
			ensureExportTable(ctx, id)
			local oldTop, var = ctx.regTop, allocReg(ctx, id, 1)
			compileExprFunction(ctx, funcId, var)
			emitExportSet(ctx, var, getExportTableReg(ctx, id), nameLid)
			ctx.regTop = oldTop
		else
			local reused, var = tryReuseLocalReg(ctx, nameLid)
			var = if reused then var else allocReg(ctx, id, 1)
			pushLocal(ctx, nameLid, var, kDefaultAllocPc)
			compileExprFunction(ctx, funcId, var)
			ctx.localDebugPc[nameLid] = if ctx.recordDebug then cBc.insnCount else ctx.localDebugPc[nameLid]
		end
	elseif k == StatFunction then
		local nameExpr, funcId = d.y, d.z
		local reg = getExprLocalReg(ctx, nameExpr)
		if reg >= 0 then
			compileExpr(ctx, funcId, reg)
		else
			local oldTop, temp = ctx.regTop, allocReg(ctx, id, 1)
			compileExpr(ctx, funcId, temp, true)
			local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, nameExpr)
			compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, temp, true, nameExpr)
			ctx.regTop = oldTop
		end
	elseif k == StatBreak or k == StatContinue then
		local ld, isCont = ctx.loopDepth, k == StatContinue
		ctx.loopContinueUsed[ld] = if isCont and ctx.loopContinueUsed[ld] == 0 then id else ctx.loopContinueUsed[ld]
		closeLocals(ctx, if isCont then ctx.loopLocalOffsetsContinue[ld] else ctx.loopLocalOffsets[ld])
		local lj = ctx.loopJumpCount + 1
		ctx.loopJumpCount, ctx.loopJumpTypes[lj] = lj, if isCont then 1 else 0
		ctx.loopJumpLabels[lj] = emitJump(OP.LOP_JUMP, 0)
	elseif k == StatTypeAlias then
		if ctx.flags.LuauExportedTypesParticipateInScc and cAliases[d.y].exported and atTopLevel(ctx) then
			ctx.exports.hasTypeExports = true
		end
	elseif ctx.flagDebugClasses and k == StatClass then
		getCompilerClass().compileClassDeclaration(ctx, id)
	elseif k ~= StatTypeFunction and k ~= StatDeclare then
		error("Unknown statement type: " .. tostring(k))
	end
end
local SHARED_DEPS: { [string]: any } = {}
SHARED_DEPS.raiseCompileError, SHARED_DEPS.allocReg, SHARED_DEPS.getLocalReg = raiseCompileError, allocReg, getLocalReg
SHARED_DEPS.getExprLocal, SHARED_DEPS.getExprLocalReg, SHARED_DEPS.getUpval = getExprLocal, getExprLocalReg, getUpval
SHARED_DEPS.setDebugLineOffset, SHARED_DEPS.patchJump, SHARED_DEPS.patchJumps =
	setDebugLineOffset, patchJump, patchJumps
SHARED_DEPS.patchLoopJumps, SHARED_DEPS.checkConstantNode, SHARED_DEPS.isConstant =
	patchLoopJumps, checkConstantNode, isConstant
SHARED_DEPS.getConstantIndex, SHARED_DEPS.emitLoadK, SHARED_DEPS.popPool = getConstantIndex, emitLoadK, popPool
SHARED_DEPS.pushPool, SHARED_DEPS.getExportTableReg, SHARED_DEPS.ensureExportTable =
	pushPool, getExportTableReg, ensureExportTable
SHARED_DEPS.checkExportedLocal, SHARED_DEPS.closeLocals, SHARED_DEPS.pushLocal =
	checkExportedLocal, closeLocals, pushLocal
SHARED_DEPS.popLocals, SHARED_DEPS.enterBlockLive, SHARED_DEPS.leaveBlockLive =
	popLocals, enterBlockLive, leaveBlockLive
SHARED_DEPS.popStatLocals, SHARED_DEPS.compileStat = popStatLocals, compileStat
SHARED_DEPS.hintTemporaryExprRegType = function(c: Ctx, eid: number, r: number, et: number, il: number)
	hintTempType(c, eid, r, et, il, true)
end
SHARED_DEPS.patchSkipCOrThrow = function(c: Ctx, nodeId: number, jl: number, tl: number)
	if not cBc:patchSkipC(jl, tl) then
		local loc = cLocs[nodeId]
		raiseCompileError(c, loc.x, loc.y, JUMP_LIM)
	end
end
SHARED_DEPS.tryInlineCallExpr = function(c: Ctx, eid: number, d: vector, t: number, tc: number, mr: boolean): boolean
	return c.optimizationLevel >= 2
		and (cachedTryInline or loadCompilerInline().tryInlineCallExpr)(c, eid, d, t, tc, mr)
end
SHARED_DEPS.computePrivateFieldInfo = function(c: Ctx, sym: number, s: number, f: number): (number, number, boolean)
	return getCompilerClass().computePrivateFieldInfo(c, sym, s, f)
end
SHARED_DEPS.compilePrivateFieldAccess = function(c: Ctx, exprId: number, t: number, sr: number, w: boolean?)
	getCompilerClass().compilePrivateFieldAccess(c, exprId, t, sr, w)
end
function getCompilerClass(): any
	if CompilerClassMod == nil then
		CompilerClassMod = require("./CompilerClass")
		CompilerClassMod.bind(SHARED_DEPS)
	end
	return CompilerClassMod
end
function loadCompilerInline(): any
	if CompilerInlineMod == nil then
		local mod = require("./CompilerInline")
		mod.bind(SHARED_DEPS)
		CompilerInlineMod, cachedTryInline, cachedVisitLocal, cachedUnrollFor =
			mod, mod.tryInlineCallExpr, mod.visitAstLocalNode, mod.tryCompileUnrolledFor
	end
	return CompilerInlineMod
end
CompilerExpr.bind(SHARED_DEPS)

local retSt = { returnsOne = true, returnKind = ReturnKind.None, returnLocal = 0, funcArgsList = 1, funcArgCount = 0 }
local function visitAnalyzeReturn(ctx: Ctx, id: number)
	if id == 0 then
		return
	end
	local d = cNodes[id]
	local k = d.x
	if k == StatReturn then
		local listId = d.y
		local cnt = cLists[listId]
		if cnt == 1 and not isExprMultRet(ctx, cLists[listId + 1]) then
			local elId, kind, locId = getExprLocal(ctx, cLists[listId + 1]), ReturnKind.Expression, 0
			if elId ~= 0 then
				local ed = cNodes[elId]
				if ed.z == 0 then
					kind, locId = ReturnKind.Local, ed.y
					local al = retSt.funcArgsList
					for i = 1, retSt.funcArgCount do
						if cLists[al + i] == locId then
							kind = ReturnKind.Parameter
							break
						end
					end
				end
			end
			if retSt.returnKind == ReturnKind.None then
				retSt.returnKind, retSt.returnLocal = kind, locId
			elseif retSt.returnKind ~= kind or retSt.returnLocal ~= locId then
				retSt.returnKind, retSt.returnLocal = ReturnKind.Unknown, 0
			end
		else
			retSt.returnsOne, retSt.returnKind, retSt.returnLocal = false, ReturnKind.Unknown, 0
		end
	elseif k == StatBlock then
		local body = d.y
		for i = 1, cLists[body] do
			visitAnalyzeReturn(ctx, cLists[body + i])
		end
	elseif k == StatIf then
		visitAnalyzeReturn(ctx, d.z)
		visitAnalyzeReturn(ctx, cNodes[id + 1].x)
	elseif k == StatWhile or k == StatRepeat then
		visitAnalyzeReturn(ctx, d.z)
	elseif k == StatFor then
		visitAnalyzeReturn(ctx, cNodes[id + 1].z)
	elseif k == StatForIn then
		visitAnalyzeReturn(ctx, cNodes[id + 1].x)
	end
end

local function compileFunction(
	ctx: Ctx,
	funcId: number,
	protoflags: number,
	bodyOverride: number?,
	recOverride: CompileSyntax.FunctionRecord?
): (number, number)
	local oldTop, fl, ex = ctx.regTop, ctx.flags, ctx.exports
	local bodyId: number, fnRec: CompileSyntax.FunctionRecord, loc: vector
	if recOverride ~= nil then
		bodyId, fnRec, loc = bodyOverride :: number, recOverride, cLocs[ctx.rootId]
	else
		local fd = cNodes[funcId]
		bodyId, fnRec, loc = fd.y, cFuncRecs[fd.z], cLocs[funcId]
	end
	ctx.currentFunctionId, ctx.currentFunctionRec = funcId, fnRec
	local sc, argsList = if fnRec.self ~= 0 then 1 else 0, fnRec.args
	local ac = cLists[argsList]
	local fid = cBc:beginFunction(sc + ac, fnRec.vararg)
	if ctx.debugLevel >= 1 then
		cBc.debugLine = loc.z + 1
	end
	if ctx.flagExportValue and fl.LuauOptimizeExportTable and atTopLevel(ctx) and #ex.exportedVariables < 32 then
		local shape, length, hasConst, vars, ok = ctx.scratchTableShape, 0, false, ctx.vars, true
		for _, lid in ex.exportedVariables do
			if vars.owner[lid] == nil then
				local ll = cLLoc[lid]
				raiseCompileError(ctx, ll.x, ll.y, "Local does not have corresponding variable")
			end
			local kcid = bcbAddConstStr(cBc, cStrings[cLName[lid]])
			if kcid < 0 then
				ok = false
				break
			end
			length += 1
			shape.keys[length], shape.constants[length] = kcid, -1
			if vars.init[lid] ~= 0 and vars.constant[lid] and not vars.written[lid] then
				local vcid = getConstantIndex(ctx, vars.init[lid])
				if vcid < 0 then
					ok = false
					break
				end
				shape.constants[length], hasConst = vcid, true
			end
		end
		if ok and length > 0 then
			shape.length, shape.hasConstants = length, hasConst
			ex.exportedTableCid = cBc:addConstantTable(shape)
		end
	end
	if ctx.flagDebugClasses and ctx.enclosingClasses[funcId] then
		local classes = ctx.enclosingClasses[funcId]
		if #ctx.upvals + #classes > kMaxUpval then
			local dn = if fnRec.debugname ~= 0 then cStrings[fnRec.debugname] else ""
			errOutOf(ctx, loc.x, loc.y, "upvalue", dn, kMaxUpval)
		end
		for _ = 1, #classes do
			ctx.upvals[#ctx.upvals + 1] = kInvalidUpval
		end
	end
	if fnRec.vararg then
		bcbEmitABC(cBc, OP.LOP_PREPVARARGS, sc + ac, 0, 0)
	end
	local args = allocReg(ctx, funcId, sc + ac)
	if fnRec.self ~= 0 then
		pushLocal(ctx, fnRec.self, args, kDefaultAllocPc)
	end
	for i = 1, ac do
		pushLocal(ctx, cLists[argsList + i], args + sc + i - 1, kDefaultAllocPc)
	end
	ctx.argCount = #ctx.localStack
	local tc = if #ctx.inlineFrames == 0 and ctx.trialDepth == 0 then ctx.alwaysTermCache else nil
	local term = compileBlockBody(ctx, bodyId, tc)
	local hasTypeOnly = fl.LuauExportedTypesParticipateInScc and ex.hasTypeExports and not ex.hasModuleReturn
	if ctx.flagExportValue and atTopLevel(ctx) and (not isExportsEmpty(ctx) or hasTypeOnly) then
		setDebugLineFinish(ctx, bodyId)
		compileExportTable(ctx)
	elseif not term then
		setDebugLineFinish(ctx, bodyId)
		closeLocals(ctx, 0)
		bcbEmitABC(cBc, OP.LOP_RETURN, 0, 1, 0)
	end
	cBc:setDebugFunctionLineDefined(loc.z + 1)
	if ctx.debugLevel >= 1 and fnRec.debugname ~= 0 then
		cBc:setDebugFunctionName(cStrings[fnRec.debugname])
	end
	if #ctx.upvals > 0 and (ctx.debugLevel >= 2 or ctx.typeInfoLevel >= 1) then
		local classes = if ctx.flagDebugClasses then ctx.enclosingClasses[funcId] else nil
		for i, l in ctx.upvals do
			if ctx.debugLevel >= 2 then
				local un = if l == kInvalidUpval
					then getCompilerClass().getClassNodeName(ctx, cClasses[cNodes[classes[i]].y])
					else cStrings[cLName[l]]
				cBc:pushDebugUpval(un)
			end
			if ctx.typeInfoLevel >= 1 then
				cBc:pushUpvalTypeInfo(ctx.localTypes[l] or Types.LBC_TYPE_ANY)
			end
		end
	end
	popLocals(ctx, 0)
	if ctx.optimizationLevel >= 1 then
		cBc:foldJumps()
	end
	if cBc:expandJumps() then
		raiseCompileError(ctx, loc.x, loc.y, JUMP_LIM)
	end
	if cBc.insnCount > kMaxInsn then
		local msg = "Exceeded function instruction limit; split the function into parts to compile"
		raiseCompileError(ctx, loc.x, loc.y, msg)
	end
	if ctx.functionTypes[funcId] ~= nil then
		cBc:setFunctionTypeInfo(ctx.functionTypes[funcId])
	end
	local topD = fnRec.functionDepth == 0
	local pfCold = if topD and not ctx.hasLoops then ProtoFlags.LPF_NATIVE_COLD else 0
	local pfNat = if ctx.allowDirectives and fnRec.native then ProtoFlags.LPF_NATIVE_FUNCTION else 0
	local pfExp = if topD and ((ctx.flagExportValue and not isExportsEmpty(ctx)) or hasTypeOnly)
		then ProtoFlags.LPF_USES_EXPORT
		else 0
	protoflags = bit32.bor(protoflags, pfCold, pfNat, pfExp)
	local isNoInl = fl.LuauNoInline and fnRec.noInline
	local noEnv = not ctx.getfenvUsed and not ctx.setfenvUsed
	local isInl = not ctx.hasMultiRet
		and noEnv
		and not (fl.LuauCompileRequireNoInline and ctx.hasRequire)
		and not isNoInl
	local hasCost, costLo, costHi = false, 0, 0
	if isInl and #ctx.upvals == 0 then
		protoflags = bit32.bor(protoflags, ProtoFlags.LPF_INLINABLE)
		costLo, costHi = (cachedModelCost or getCompilerTypes().modelCost)(ctx, bodyId, argsList, 0, tc)
		hasCost = true
	end
	cBc:endFunction(ctx.stackSize, #ctx.upvals, protoflags, costLo, costHi)
	if recOverride == nil then
		local f: any = { id = fid, upvals = if #ctx.upvals == 0 then EMPTY_UPVALS else table.clone(ctx.upvals) }
		f.costLo, f.costHi, f.stackSize, f.canInline, f.returnsOne = costLo, costHi, ctx.stackSize, false, false
		f.returnKind, f.returnLocal, f.returnLocalCaptured = ReturnKind.None, 0, false
		ctx.functions[funcId] = f
		if ctx.optimizationLevel >= 2 and not fnRec.vararg and fnRec.self == 0 and noEnv then
			f.canInline = not isNoInl
			ctx.hasInlineable = ctx.hasInlineable or f.canInline
			if not hasCost then
				f.costLo, f.costHi = (cachedModelCost or getCompilerTypes().modelCost)(ctx, bodyId, argsList, 0, tc)
			end
			if CompilerFolding.alwaysTerminates(ctx.tree, cCT, cCV, bodyId, tc) then
				retSt.returnsOne, retSt.returnKind, retSt.returnLocal = true, ReturnKind.None, 0
				retSt.funcArgsList, retSt.funcArgCount = argsList, ac
				visitAnalyzeReturn(ctx, bodyId)
				f.returnsOne, f.returnKind, f.returnLocal = retSt.returnsOne, retSt.returnKind, retSt.returnLocal
				f.returnLocalCaptured = retSt.returnLocal ~= 0 and ctx.localCaptured[retSt.returnLocal] == true
			end
		end
	end
	if #ctx.upvals > 0 then
		table.clear(ctx.upvals)
		table.clear(ctx.upvalMap)
	end
	if #ctx.freeList > 0 then
		table.clear(ctx.freeList)
	end
	ctx.stackSize, ctx.blockLiveCount, ctx.curBlockOwner, ctx.curBlockBase = 0, 0, 0, 0
	ctx.curBlockMinFinish, ctx.argCount, ctx.hasLoops, ctx.hasMultiRet = math.huge, 0, false, false
	ctx.hasRequire, ctx.currentFunctionId, ctx.currentFunctionRec, ctx.regTop = false, 0, nil, oldTop
	return fid, protoflags
end
local function isFiniteInt(v: any, minVal: number, maxVal: number?): boolean
	return type(v) == "number"
		and v == v
		and v >= minVal
		and v ~= math.huge
		and (maxVal == nil or v <= maxVal)
		and math.floor(v) == v
end
local OPT_SPEC: { [string]: any } = {}
local S_OPT =
	"libraryMemberTypeCb:function libraryMemberConstantCb:function parse:table allowDirectives:boolean dumpFlags:uint maxInstructions:posint encoder:enc flags:flags"
for k, v in string.gmatch(S_OPT, "(%w+):(%w+)") do
	OPT_SPEC[k :: string] = v
end
local S_LIM = "optimizationLevel:2 debugLevel:2 typeInfoLevel:1 coverageLevel:2 vectorPrecision:1"
for k, m in string.gmatch(S_LIM, "(%w+):(%d)") do
	OPT_SPEC[k :: string] = tonumber(m)
end
for k in string.gmatch("vectorLib vectorCtor vectorType", "%S+") do
	OPT_SPEC[k] = "string"
end
for k in string.gmatch("mutableGlobals userdataTypes librariesWithKnownMembers disabledBuiltins", "%S+") do
	OPT_SPEC[k] = "strlist"
end
table.freeze(OPT_SPEC)
local function badOpt(k: any, msg: string)
	CallerError.throw("Invalid CompileOptions." .. tostring(k) .. ": " .. msg, 3)
end
local function validateCompileOptions(opts: CompileOptions?)
	if opts == nil then
		return
	elseif type(opts) ~= "table" or getmetatable(opts :: any) ~= nil then
		CallerError.throw(
			if type(opts) ~= "table"
				then "Invalid CompileOptions: expected table"
				else "Invalid CompileOptions: metatables are not allowed",
			2
		)
	end
	for k, v in opts :: { [any]: any } do
		local sp = OPT_SPEC[k]
		if sp == nil then
			CallerError.throw("Unknown CompileOptions key: " .. tostring(k) .. Suggest.hint(k, OPT_SPEC), 2)
		elseif type(sp) == "number" then
			if not isFiniteInt(v, 0, sp) then
				badOpt(k, "expected integer in 0.." .. sp)
			end
		elseif sp == "strlist" then
			local ok = type(v) == "table" and getmetatable(v :: any) == nil
			local count, n = 0, if ok then #v else 0
			for idx, item in (if ok then v else EMPTY_NUM_MAP) do
				if not isFiniteInt(idx, 1, n) or type(item) ~= "string" then
					ok = false
					break
				end
				count += 1
			end
			if not ok or count ~= n then
				badOpt(k, "expected array of strings")
			elseif k == "userdataTypes" then
				for i = 1, n do
					if #(v[i] :: string) == 0 then
						badOpt(k, "expected non-empty userdata type names")
					end
				end
			end
		elseif sp == "uint" or sp == "posint" then
			local pos = sp == "posint"
			if not isFiniteInt(v, if pos then 1 else 0) then
				badOpt(k, if pos then "expected positive finite integer" else "expected non-negative integer")
			end
		elseif sp == "enc" then
			if type(v) ~= "function" and not (type(v) == "table" and type(v.encode) == "function") then
				badOpt(k, "expected function or { encode = function }")
			end
		elseif sp == "flags" then
			if type(v) ~= "table" or getmetatable(v :: any) ~= nil then
				badOpt(k, if type(v) ~= "table" then "expected table" else "metatables are not allowed")
			end
			for fk, fv in v do
				local dv = (CompilerFlags :: { [string]: any })[fk]
				if dv == nil then
					CallerError.throw(
						"Unknown compiler flag: " .. tostring(fk) .. Suggest.hint(fk, CompilerFlags :: any),
						2
					)
				elseif type(fv) ~= type(dv) or (type(fv) == "number" and not isFiniteInt(fv, 0)) then
					CallerError.throw("Invalid compiler flag value for " .. tostring(fk), 2)
				end
			end
		elseif type(v) ~= sp then
			badOpt(k, "expected " .. sp)
		end
	end
end
local sharedDefaultOpts: CompileOptions = (
	table.freeze({ optimizationLevel = 1, debugLevel = 1, typeInfoLevel = 0, coverageLevel = 0 }) :: any
) :: CompileOptions
local POOLS: any = {
	sCtx = nil,
	sCtxOwner = nil,
	lCtx = nil,
	lCtxOwner = nil,
	sTree = nil,
	sTreeOwner = nil,
	lTree = nil,
	lTreeOwner = nil,
	sBcb = nil,
	sBcbOwner = nil,
	lBcb = nil,
	lBcbOwner = nil,
}
local DUMMY_EMPTY: any = table.freeze({})
local S_NA = "constTypes constVals exprTypes builtins alwaysTermCache functions"
local S_BA =
	"localReg localAllocated localCaptured localReused localDebugPc localAllocPc locstantTypes locstantVals tableConstants localTypes"
local S_TB_ARR =
	"inlineBuiltins inlineBuiltinKeys inlineBuiltinOldVals inlineArgLocalIds inlineArgRegs inlineArgAllocPcs inlineArgInits inlineArgTypes inlineArgVals inlineFramePool localStack upvals enclosingClasses loopJumpTypes loopJumpLabels loopLocalOffsets loopLocalOffsetsContinue loopContinueUsed inlineFrames captureTypes captureData scratchKeyValOrder freeList blockLiveLocalIds blockLiveStackIdx blockLiveFinishes"
local S_TB_MAP =
	"symbolHashes symbolStrRefs funcHasCalls funcReadTableLocal shareClosureCache shareClosureVisiting constTableFieldCache builtinInitVisited globals tableShapes userdataTypes functionTypes regCaptured upvalMap classPrivateFieldOffsets localUses"
local S_TB_ARR_CORE = "localStack freeList blockLiveLocalIds blockLiveStackIdx blockLiveFinishes scratchKeyValOrder"
local S_TB_ARR_FN = "upvals captureTypes captureData"
local S_TB_ARR_INL =
	"inlineBuiltins inlineBuiltinKeys inlineBuiltinOldVals inlineArgLocalIds inlineArgRegs inlineArgAllocPcs inlineArgInits inlineArgTypes inlineArgVals inlineFramePool inlineFrames"
local S_TB_MAP_CORE = "constTableFieldCache builtinInitVisited tableShapes regCaptured localUses"
local S_TB_MAP_FN = "funcHasCalls funcReadTableLocal shareClosureCache shareClosureVisiting functionTypes upvalMap"
local CTX_NODE_ARR, CTX_BIND_ARR, CTX_TB_ARR, CTX_TB_MAP =
	string.split(S_NA, " "), string.split(S_BA, " "), string.split(S_TB_ARR, " "), string.split(S_TB_MAP, " ")
local CTX_MAP_CORE, CTX_MAP_FN = string.split(S_TB_MAP_CORE, " "), string.split(S_TB_MAP_FN, " ")
local CTX_ARR_CORE, CTX_ARR_FN, CTX_ARR_INL =
	string.split(S_TB_ARR_CORE, " "), string.split(S_TB_ARR_FN, " "), string.split(S_TB_ARR_INL, " ")
local CTX_LAZY_TABLES = string.split(
	"tmTypeAliases tmAliasNames tmAliasPrevs tmBcMemo tmFnRetTy tmSeen tmWorkTy tmWorkAlias tmWorkMemo",
	" "
)
local function buildSubList(c: any, keys: { string }): { any }
	local out: { any } = table.create(#keys)
	for i = 1, #keys do
		out[i] = c[keys[i]]
	end
	return out
end
local function rebuildClearLists(c: any)
	c._clearAll = buildSubList(c, CTX_MAP_CORE)
	c._clearFnMaps = buildSubList(c, CTX_MAP_FN)
	c._clearArr = buildSubList(c, CTX_ARR_CORE)
	c._clearFnArrs = buildSubList(c, CTX_ARR_FN)
	c._clearInlArrs = buildSubList(c, CTX_ARR_INL)
end
local function createCompilerCtx(bytecode: any, tree: CompileSyntax.CompileTree, inputOpts: CompileOptions?): Ctx
	local lineStarts = tree.lineStarts
	local opts: CompileOptions = if inputOpts ~= nil then inputOpts else sharedDefaultOpts
	local optL, dbgL, tiL = opts.optimizationLevel or 1, opts.debugLevel or 1, opts.typeInfoLevel or 0
	local covL, vecP, allowDir, mainFlags =
		opts.coverageLevel or 0, opts.vectorPrecision or 0, opts.allowDirectives ~= false, 0
	if allowDir and #tree.hotcomments > 0 then
		for _, hc in tree.hotcomments do
			if hc.header and string.sub(hc.content, 1, 9) == "optimize " then
				optL = math.clamp(tonumber(string.match(string.sub(hc.content, 10), "^%s*([+-]?%d+)")) or 0, 0, 2)
			elseif hc.header and hc.content == "native" then
				mainFlags, optL, tiL = bit32.bor(mainFlags, ProtoFlags.LPF_NATIVE_MODULE), 2, 1
			end
		end
	end
	local fl: { [string]: any } = bytecode.flags
	local useEx = fl.LuauExportValueSyntax == true
	local allocEx = useEx
		or fl.LuauOptimizeExportTable == true
		or fl.LuauExportedTypesParticipateInScc == true
		or fl.DebugLuauUserDefinedClasses == true
	local origBind = tree.localCount
	local expLid = if useEx then origBind + 1 else 0
	local nNodes, nBinds = tree.nodeCount, origBind + (if useEx then 1 else 0)
	local c: any
	local wantSmall = nNodes <= 512 and nBinds <= 128
	local ownerKey, slotKey = if wantSmall then "sCtxOwner" else "lCtxOwner", if wantSmall then "sCtx" else "lCtx"
	local owner = POOLS[ownerKey]
	local ctxBusy = owner ~= nil and coroutine.status(owner) ~= "dead"
	if not ctxBusy and POOLS[slotKey] ~= nil then
		POOLS[ownerKey], c = coroutine.running(), POOLS[slotKey]
	else
		local tier = 0
		if not ctxBusy then
			POOLS[ownerKey] = coroutine.running()
			tier = if wantSmall then 1 else 2
		end
		c = {
			_poolTier = tier,
			nodeCap = 0,
			bindCap = 0,
			vars = CompilerFolding.createVariables(nBinds),
			inlineVarc = table.create(8, false),
			mainRec = {
				native = false,
				noInline = false,
				checked = false,
				vararg = true,
				self = 0,
				args = 1,
				generics = 1,
				returnAnnotation = 0,
				functionDepth = 0,
				debugname = 0,
				startLine = 0,
				endLine = 0,
			},
		}
		c.exprChanges, c.localChanges =
			CompilerFolding.createChangeStack(false), CompilerFolding.createChangeStack(true)
		c.scratchTableShape =
			{ keys = table.create(32, 0), constants = table.create(32, -1), length = 0, hasConstants = false }
		for _, k in CTX_TB_ARR do
			c[k] = {}
		end
		for _, k in CTX_TB_MAP do
			c[k] = {}
		end
		c.jumpListPool, c.keyValMapPool, c.concatPool, c.assignScratchPool = {}, {}, {}, {}
		if tier ~= 0 and POOLS[slotKey] == nil then
			POOLS[slotKey] = c
		end
	end
	local rebuilt = false
	if nNodes > c.nodeCap or c.constTypes == nil then
		c.nodeCap = math.max(nNodes, 64)
		for _, k in CTX_NODE_ARR do
			c[k] = table.create(c.nodeCap)
		end
		rebuilt = true
	end
	if nBinds > c.bindCap or c.localReg == nil or c.vars == nil then
		c.bindCap = math.max(nBinds, 32)
		c.vars = CompilerFolding.createVariables(c.bindCap)
		for _, k in CTX_BIND_ARR do
			c[k] = table.create(c.bindCap)
		end
		rebuilt = true
	end
	if rebuilt or c._clearAll == nil then
		rebuildClearLists(c)
	end
	c.trialDepth, c.inlineBuiltinTop, c.inlineArgTop, c.regTop, c.stackSize = 0, 0, 0, 0, 0
	c.argCount, c.currentFunctionId, c.blockDepth, c.activeLocals, c.loopJumpCount = 0, 0, 0, 0, 0
	c.loopDepth, c.curBlockOwner, c.curBlockBase, c.blockLiveCount = 0, 0, 0, 0
	c.getfenvUsed, c.setfenvUsed, c.hasTypeAliases, c.hasClasses, c.hasInlineable = false, false, false, false, false
	c.hasBuiltins, c.foldedOnce, c.hasLoops, c.hasMultiRet, c.hasRequire = false, false, false, false, false
	c.bytecode, c.tree = bytecode, tree
	c.origNodeCount, c.origBindingCount, c.origSymbolCount = tree.nodeCount, origBind, tree.stringCount
	c.nodes, c.locs, c.lists, c.strings, c.numbers, c.symbolByName =
		tree.nodes, tree.locations, tree.lists, tree.strings, tree.numbers, tree.stringByName
	c.localName, c.localDepth, c.localLoopDepth, c.localShadow, c.localAnn, c.localFlags, c.localLoc =
		tree.localName,
		tree.localDepth,
		tree.localLoopDepth,
		tree.localShadow,
		tree.localAnn,
		tree.localFlags,
		tree.localLoc
	c.funcRecs, c.aliases, c.classes, c.lineStarts = tree.functions, tree.aliases, tree.classes, lineStarts
	c.lastLineIdx, c.lastLineStart, c.lastLineEnd, c.lastLineNum = 1, lineStarts[1] or 0, lineStarts[2] or math.huge, 1
	c.opts, c.optimizationLevel, c.debugLevel, c.typeInfoLevel = opts, optL, dbgL, tiL
	c.recordDebug, c.coverageLevel, c.vectorPrecision, c.flags = dbgL >= 2 or tiL >= 1, covL, vecP, fl
	c.flagExportValue, c.flagExpIfLocal = useEx, fl.LuauExperimentalIfLocalSyntax == true
	c.flagExpWhileLocal, c.flagDebugClasses =
		fl.LuauExperimentalWhileLocalSyntax == true, fl.DebugLuauUserDefinedClasses == true
	c.needsRemarks, c.mainFlags, c.rootId, c.allowDirectives =
		bytecode:needsDebugRemarks(), mainFlags, tree.root, allowDir
	c.exportTableLocalId, c.curBlockMinFinish = expLid, math.huge
	c.builtinsFold, c.builtinsFoldLibraryK, c.currentFunctionRec, c.currClasses = nil, nil, nil, nil
	c.exports = if allocEx then mkExports() else EMPTY_EXPORTS
	c.scratchTableShape.length, c.scratchTableShape.hasConstants = 0, false
	if useEx then
		local symMap = tree.stringByName
		local expSym = symMap["__EXP"]
		if expSym == nil then
			tree.stringCount += 1
			expSym = tree.stringCount
			tree.strings[expSym] = "__EXP"
			symMap["__EXP"] = expSym
		end
		tree.localCount = expLid
		tree.localName[expLid] = expSym
		tree.localDepth[expLid] = 0
		tree.localLoopDepth[expLid] = 0
		tree.localShadow[expLid] = 0
		tree.localAnn[expLid] = 0
		tree.localFlags[expLid] = 1
		tree.localLoc[expLid] = vector.create(0, 0, 0)
	end
	return c
end
local function releaseCompilerCtx(ctx: Ctx, prevActiveCtx: Ctx?)
	setActiveCtx(prevActiveCtx)
	if activeCtx == nil then
		CompilerFolding.clearFoldState()
	end
	local tier = (ctx :: any)._poolTier
	if tier == 0 then
		return
	end
	local isSmall = tier == 1
	local slotKey, ownerKey = if isSmall then "sCtx" else "lCtx", if isSmall then "sCtxOwner" else "lCtxOwner"
	if ctx ~= POOLS[slotKey] then
		return
	end
	local maxCapN, maxCapB = if isSmall then 512 else 65536, if isSmall then 128 else 16384
	if ctx.nodeCap > maxCapN or ctx.bindCap > maxCapB then
		ctx.vars = nil :: any
		POOLS[slotKey] = nil
		POOLS[ownerKey] = nil
		return
	end
	local maxN = ctx.origNodeCount + 1
	local maxB = math.max(ctx.origBindingCount, ctx.tree.localCount)
	local maxSym = ctx.tree.stringCount
	local hasFuncs = ctx.tree.funcCount > 0 or ctx.hasClasses or ctx.tree.hasClasses
	local hasCls = ctx.hasClasses or ctx.tree.hasClasses
	local hasUd = ctx.opts.userdataTypes ~= nil
	ctx.currentFunctionId, ctx.currentFunctionRec, ctx.exports, ctx.currClasses = 0, nil, EMPTY_EXPORTS, nil
	ctx.builtinsFold, ctx.builtinsFoldLibraryK = nil, nil
	local ec = ctx.exprChanges
	ec.top = 0
	if #ec.keys > 4096 then
		ctx.exprChanges = CompilerFolding.createChangeStack(false)
	elseif #ec.keys > 0 then
		table.clear(ec.keys)
		table.clear(ec.prevTypes)
		table.clear(ec.prevVals)
	end
	local lc = ctx.localChanges
	lc.top = 0
	if #lc.keys > 4096 then
		ctx.localChanges = CompilerFolding.createChangeStack(true)
	elseif #lc.keys > 0 then
		table.clear(lc.keys)
		table.clear(lc.prevTypes)
		table.clear(lc.prevVals)
		if lc.prevConsts then
			table.clear(lc.prevConsts)
		end
	end
	local rangeB = maxB <= 512 or maxB * 6 < ctx.bindCap
	CompilerFolding.clearVariables(ctx.vars, if rangeB then maxB else nil)
	local tmResExpr = (ctx :: any).tmResExpr
	if maxN <= 512 or maxN * 6 < ctx.nodeCap then
		local ct, cv, et, bi, atc, fns =
			ctx.constTypes, ctx.constVals, ctx.exprTypes, ctx.builtins, ctx.alwaysTermCache, ctx.functions
		if tmResExpr ~= nil then
			for i = 1, maxN do
				ct[i], cv[i], et[i], bi[i], atc[i], fns[i], tmResExpr[i] = nil, nil, nil, nil, nil, nil, nil
			end
		else
			for i = 1, maxN do
				ct[i], cv[i], et[i], bi[i], atc[i], fns[i] = nil, nil, nil, nil, nil, nil
			end
		end
	else
		table.clear(ctx.constTypes)
		table.clear(ctx.constVals)
		table.clear(ctx.exprTypes)
		table.clear(ctx.builtins)
		table.clear(ctx.alwaysTermCache)
		table.clear(ctx.functions)
		if tmResExpr ~= nil then
			table.clear(tmResExpr)
		end
	end
	local tmResLoc = (ctx :: any).tmResLoc
	if maxB > 0 then
		if rangeB then
			local lr, la, lc2, lru, ldp, lap, lst, lsv, tc, lt =
				ctx.localReg,
				ctx.localAllocated,
				ctx.localCaptured,
				ctx.localReused,
				ctx.localDebugPc,
				ctx.localAllocPc,
				ctx.locstantTypes,
				ctx.locstantVals,
				ctx.tableConstants,
				ctx.localTypes
			if tmResLoc ~= nil then
				for i = 1, maxB do
					lr[i], la[i], lc2[i], lru[i], ldp[i], lap[i], lst[i], lsv[i], tc[i], lt[i], tmResLoc[i] =
						nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil
				end
			else
				for i = 1, maxB do
					lr[i], la[i], lc2[i], lru[i], ldp[i], lap[i], lst[i], lsv[i], tc[i], lt[i] =
						nil, nil, nil, nil, nil, nil, nil, nil, nil, nil
				end
			end
		else
			table.clear(ctx.localReg)
			table.clear(ctx.localAllocated)
			table.clear(ctx.localCaptured)
			table.clear(ctx.localReused)
			table.clear(ctx.localDebugPc)
			table.clear(ctx.localAllocPc)
			table.clear(ctx.locstantTypes)
			table.clear(ctx.locstantVals)
			table.clear(ctx.tableConstants)
			table.clear(ctx.localTypes)
			if tmResLoc ~= nil then
				table.clear(tmResLoc)
			end
		end
	end
	if maxSym <= 256 then
		local sh, sr, gl = ctx.symbolHashes, ctx.symbolStrRefs, ctx.globals
		for i = 1, maxSym do
			sh[i], sr[i], gl[i] = nil, nil, nil
		end
	else
		table.clear(ctx.symbolHashes)
		table.clear(ctx.symbolStrRefs)
		table.clear(ctx.globals)
	end
	local cl: { any } = ctx._clearAll
	for i = 1, #cl do
		local t = cl[i]
		if next(t) ~= nil then
			table.clear(t)
		end
	end
	if hasFuncs then
		local fm: { any } = (ctx :: any)._clearFnMaps
		for i = 1, #fm do
			local t = fm[i]
			if next(t) ~= nil then
				table.clear(t)
			end
		end
		local fa: { any } = (ctx :: any)._clearFnArrs
		for i = 1, #fa do
			local t = fa[i]
			if #t > 0 then
				table.clear(t)
			end
		end
	end
	if hasUd and next(ctx.userdataTypes) ~= nil then
		table.clear(ctx.userdataTypes)
	end
	if hasCls then
		if next(ctx.classPrivateFieldOffsets) ~= nil then
			table.clear(ctx.classPrivateFieldOffsets)
		end
		if next(ctx.enclosingClasses) ~= nil then
			table.clear(ctx.enclosingClasses)
		end
	end
	local ca: { any } = ctx._clearArr
	for i = 1, #ca do
		local t = ca[i]
		if #t > 0 then
			table.clear(t)
		end
	end
	if ctx.hasInlineable or #ctx.inlineFrames > 0 or #ctx.inlineFramePool > 0 then
		local ia: { any } = (ctx :: any)._clearInlArrs
		for i = 1, #ia do
			local t = ia[i]
			if #t > 0 then
				table.clear(t)
			end
		end
	end
	if (ctx :: any)._hasLazy then
		(ctx :: any)._hasLazy = false
		for i = 1, #CTX_LAZY_TABLES do
			local k = CTX_LAZY_TABLES[i]
			local t = ctx[k]
			if t ~= nil then
				if #t > 4096 then
					ctx[k] = nil
				elseif next(t) ~= nil then
					table.clear(t)
				end
			end
		end
	end
	if isSmall and ctx.tree == POOLS.sTree then
		ctx.bytecode, ctx.opts, ctx.flags = DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY
	else
		ctx.bytecode, ctx.tree, ctx.nodes, ctx.locs, ctx.lists =
			DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY
		ctx.strings, ctx.numbers, ctx.symbolByName, ctx.lineStarts = DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY
		ctx.localName, ctx.localDepth, ctx.localLoopDepth, ctx.localShadow =
			DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY
		ctx.localAnn, ctx.localFlags, ctx.localLoc = DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY
		ctx.funcRecs, ctx.aliases, ctx.classes, ctx.opts, ctx.flags =
			DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY, DUMMY_EMPTY
	end
	POOLS[ownerKey] = nil
end
local function runTrackCtx(ctx: Ctx, enableO1: boolean): ({ number }, boolean)
	CompilerFolding.assignMutable(ctx.globals, ctx.symbolByName, ctx.opts.mutableGlobals)
	return CompilerFolding.trackValuesAndAnalyzeO1(ctx, enableO1)
end
local function runCompilePipeline(ctx: Ctx, bytecode: any)
	setActiveCtx(ctx)
	local rootLoc, doO1 = cLocs[ctx.rootId], ctx.optimizationLevel >= 1
	local funcNodeIds, hasNative = runTrackCtx(ctx, doO1)
	if hasNative and ctx.allowDirectives then
		ctx.optimizationLevel, ctx.typeInfoLevel, ctx.recordDebug = 2, 1, true
		if not doO1 then
			table.clear(ctx.globals)
			CompilerFolding.clearVariables(ctx.vars)
			if ctx.flags.LuauOptimizeExportTable then
				table.clear(ctx.exports.exportedFunctions)
				table.clear(ctx.exports.exportedVariables)
			end
			funcNodeIds = runTrackCtx(ctx, true)
		end
	end
	local kl: { [number]: boolean }? = nil
	if ctx.opts.librariesWithKnownMembers then
		kl = {}
		for _, libName in ctx.opts.librariesWithKnownMembers do
			if ctx.symbolByName[libName] then
				(kl :: { [number]: boolean })[ctx.symbolByName[libName]] = true
			end
		end
	end
	if ctx.optimizationLevel >= 2 and not ctx.getfenvUsed and not ctx.setfenvUsed then
		ctx.builtinsFold = ctx.builtins
		local mSym = ctx.symbolByName["math"]
		local flk: { [number]: boolean }? = if mSym and (ctx.globals[mSym] or 0) == 0 then { [-1] = true } else nil
		if kl then
			for sym in kl do
				if (ctx.globals[sym] or 0) == 0 then
					flk = flk or {}
					(flk :: { [number]: boolean })[sym] = true
				end
			end
		end
		ctx.builtinsFoldLibraryK = flk
	end
	if ctx.debugLevel == 0 and not bit32.btest(bytecode.dumpFlags, BytecodeBuilder.DumpFlags.Lines) then
		bytecode:setNoDebugLines(true)
	end
	if ctx.optimizationLevel >= 1 then
		CompilerFolding.foldConstants(ctx, ctx.rootId, nil, nil, ctx.funcReadTableLocal)
	end
	if ctx.opts.userdataTypes then
		if #ctx.opts.userdataTypes > (Types.LBC_TYPE_TAGGED_USERDATA_END - Types.LBC_TYPE_TAGGED_USERDATA_BASE) then
			local msg = "Exceeded userdata type limit in the compilation options"
			raiseCompileError(ctx, rootLoc.x, rootLoc.y, msg)
		end
		for _, udName in ctx.opts.userdataTypes do
			ctx.userdataTypes[udName] = bytecode:addUserdataType(udName)
		end
	end
	if ctx.typeInfoLevel >= 1 or ctx.optimizationLevel >= 2 then
		getCompilerTypes().buildTypeMap(ctx, kl)
	end
	if ctx.flagDebugClasses and (ctx.tree.hasClasses or ctx.hasClasses) then
		getCompilerClass().runClassVisitor(ctx, ctx.rootId)
	end
	local pfNat, pfMod = ProtoFlags.LPF_NATIVE_FUNCTION, ProtoFlags.LPF_NATIVE_MODULE
	for _, exprId in funcNodeIds do
		ctx.currClasses = if ctx.flagDebugClasses then ctx.enclosingClasses[exprId] else nil
		local _, pf = compileFunction(ctx, exprId, 0)
		ctx.currClasses = nil
		if bit32.btest(pf, pfNat) and not bit32.btest(ctx.mainFlags, pfMod) then
			ctx.mainFlags = bit32.bor(ctx.mainFlags, pfNat)
		end
	end
	local mainRec: CompileSyntax.FunctionRecord = (ctx :: any).mainRec
	mainRec.startLine, mainRec.endLine = rootLoc.z, rootLoc.z
	local mainId = ctx.tree.nodeCount + 1
	cLocs[mainId] = rootLoc
	bytecode:setMainFunction(compileFunction(ctx, mainId, ctx.mainFlags, ctx.rootId, mainRec))
	bytecode:finalize()
end
local function parseErrObj(line: number, s: number, f: number, msg: string): any
	return { status = "parseError", line = line, start = s, finish = f, message = msg }
end
local function checkParseResultError(pr: any): any?
	if
		type(pr) ~= "table"
		or type(pr.arena) ~= "table"
		or type(pr.arena.nodes) ~= "table"
		or type(pr.arena.kinds) ~= "table"
		or type(pr.arena.starts) ~= "table"
		or type(pr.arena.finishes) ~= "table"
		or type(pr.arena.bindings) ~= "table"
		or type(pr.arena.symbols) ~= "table"
		or type(pr.arena.listFirsts) ~= "table"
		or type(pr.arena.listCounts) ~= "table"
		or type(pr.arena.listValues) ~= "table"
		or type(pr.source) ~= "string"
		or type(pr.lineStarts) ~= "table"
	then
		return parseErrObj(1, 0, 0, "Invalid ParseResult")
	elseif type(pr.diagnostics) == "table" and #pr.diagnostics > 0 then
		local d, ls, line = pr.diagnostics[1], pr.lineStarts, 1
		local startOff = d.start
		if type(ls) == "table" and #ls > 0 then
			local n = #ls
			if startOff <= ls[n] or (pr :: any).lineStartsComplete then
				line = findLineIdx(ls, 1, n, startOff)
			else
				line = n
				local cur = ls[n] + 1
				while cur <= startOff do
					local at = string.find(pr.source, "\n", cur, true)
					if not at or at > startOff then
						break
					end
					line, cur = line + 1, at + 1
				end
			end
		end
		return parseErrObj(line, startOff, d.finish, d.message)
	elseif pr.status == "cancelled" or pr.status ~= "ok" or pr.root == nil or pr.root == 0 then
		local msg = if pr.status == "cancelled" then "Parse cancelled" else "Parse failed without AST root"
		return parseErrObj(1, 0, 0, msg)
	end
	local rn = pr.arena.nodes[pr.root]
	if not rn or rn.kind ~= AK.AstStatBlock then
		local s, f = if rn then rn.start or 0 else 0, if rn then rn.finish or 0 else 0
		return parseErrObj(1, s, f, "Compile requires a chunk ParseResult with an AstStatBlock root")
	end
	return nil
end
local RESULT_BCB_OPTS = table.freeze({ serializeBytes = true, retainProto = false })
local RESULT_ENC_OPTS = table.freeze({ serializeBytes = true, retainProto = true })
local PROTO_BCB_OPTS = table.freeze({ serializeBytes = false, retainProto = true })
local function releasePooledTree(tier: number)
	if tier == 1 then
		local t = POOLS.sTree
		if t ~= nil and (t.nodeCount > 512 or t.localCount > 128 or t.listTop > 1024 or t.stringCount > 128) then
			POOLS.sTree = nil
		end
		POOLS.sTreeOwner = nil
	elseif tier == 2 then
		local t = POOLS.lTree
		if t ~= nil and (t.nodeCount > 65536 or t.localCount > 16384 or t.listTop > 65536) then
			POOLS.lTree = nil
		end
		POOLS.lTreeOwner = nil
	end
end
local function acquireTree(wantSmall: boolean): (CompileSyntax.CompileTree, number)
	local ownerKey, slotKey = if wantSmall then "sTreeOwner" else "lTreeOwner", if wantSmall then "sTree" else "lTree"
	local owner = POOLS[ownerKey]
	local busy = owner ~= nil and coroutine.status(owner) ~= "dead"
	if not busy then
		POOLS[ownerKey] = coroutine.running()
		if POOLS[slotKey] == nil then
			POOLS[slotKey] = CompileSyntax.newTree()
		end
		return POOLS[slotKey] :: CompileSyntax.CompileTree, if wantSmall then 1 else 2
	end
	return CompileSyntax.newTree(), 0
end
local function releasePooledBcb(tier: number)
	local slotKey, ownerKey = if tier == 1 then "sBcb" else "lBcb", if tier == 1 then "sBcbOwner" else "lBcbOwner"
	local b = POOLS[slotKey]
	if b ~= nil then
		local fw = b.funcWriter
		local drop = if tier == 1
			then (b.insnCap > 512 or (fw ~= nil and fw.cap > 8192) or #b.stringList > 128)
			else (b.insnCap > 16384 or (fw ~= nil and fw.cap > 262144) or #b.stringList > 16384)
		if drop then
			POOLS[slotKey] = nil
		else
			b.bytecode = ""
			b.capturedProtos = nil
			b.resolvedProtoModule = nil
			b.encoder = nil
		end
	end
	POOLS[ownerKey] = nil
end
local frozenFlagMergeCache: { [any]: { [any]: { [string]: any } } } = setmetatable({}, { __mode = "k" }) :: any
local function resolveMergedFlags(prFlags: any, customFlags: any): any
	if defUpstreamF == nil then
		upstreamPF, studioPF = Profiles.resolve("upstream"), Profiles.resolve("studio")
		local o1, o2 = table.clone(CompilerFlags :: { [string]: any }), table.clone(CompilerFlags :: { [string]: any })
		copyInto(o1, upstreamPF)
		copyInto(o2, studioPF)
		defUpstreamF, defStudioF = table.freeze(o1), table.freeze(o2)
	end
	if customFlags == nil and (prFlags == upstreamPF or prFlags == studioPF) then
		return if prFlags == upstreamPF then defUpstreamF else defStudioF
	elseif
		customFlags ~= nil
		and table.isfrozen(customFlags :: any)
		and prFlags ~= nil
		and table.isfrozen(prFlags :: any)
	then
		local byCustom = frozenFlagMergeCache[customFlags]
		local cachedF = if byCustom ~= nil then byCustom[prFlags] else nil
		if cachedF == nil then
			local bf = table.clone(CompilerFlags :: { [string]: any })
			copyInto(bf, prFlags)
			copyInto(bf, customFlags)
			local frozenF = table.freeze(bf)
			if byCustom == nil then
				byCustom = setmetatable({}, { __mode = "k" }) :: any
				frozenFlagMergeCache[customFlags] = byCustom
			end
			(byCustom :: { [any]: { [string]: any } })[prFlags] = frozenF
			cachedF = frozenF
		end
		return cachedF
	else
		local bf = table.clone(CompilerFlags :: { [string]: any })
		copyInto(bf, prFlags)
		copyInto(bf, customFlags)
		return bf
	end
end
local function validateInput(src: any, opts: CompileOptions?)
	local st = type(src)
	if st ~= "string" and not (st == "table" and type(src.arena) == "table" and type(src.root) == "number") then
		CallerError.throw("Expected source string or ParseResult table, got " .. st, 2)
	end
	validateCompileOptions(opts)
end
local lastCreatedCtx: Ctx? = nil
local function runCompileStep(bcb: any, compileTree: CompileSyntax.CompileTree, opts: CompileOptions?, bcbOpts: any?)
	if (bcbOpts == RESULT_BCB_OPTS or bcbOpts == RESULT_ENC_OPTS) and opts and opts.dumpFlags then
		bcb:setDumpFlags(opts.dumpFlags)
		local df = BytecodeBuilder.DumpFlags
		if bit32.btest(opts.dumpFlags, bit32.bor(df.Source, df.Remarks)) then
			bcb:setDumpSource(compileTree.source)
		end
	end
	local ctx = createCompilerCtx(bcb, compileTree, opts)
	lastCreatedCtx = ctx
	runCompilePipeline(ctx, bcb)
end
local function compileWith(
	srcOrPr: any,
	opts: CompileOptions?,
	bcbOpts: any?,
	skipVal: boolean?,
	poolB: boolean?
): (boolean, any, any, PublicTypes.ParseResult, number)
	if not skipVal then
		validateInput(srcOrPr, opts)
	end
	if defUpstreamF == nil then
		upstreamPF, studioPF = Profiles.resolve("upstream"), Profiles.resolve("studio")
		local o1, o2 = table.clone(CompilerFlags :: { [string]: any }), table.clone(CompilerFlags :: { [string]: any })
		copyInto(o1, upstreamPF)
		copyInto(o2, studioPF)
		defUpstreamF, defStudioF = table.freeze(o1), table.freeze(o2)
	end
	local pr: PublicTypes.ParseResult = nil :: any
	local usedParseScratch = false
	local tree: CompileSyntax.CompileTree?, treeTier = nil, 0
	local customFlags = if opts then opts.flags else nil
	local prFlags: any = upstreamPF
	local mergedFlags: any = nil
	local curCo = coroutine.running()
	if type(srcOrPr) == "string" then
		if poolB and (opts == nil or opts.parse == nil) then
			mergedFlags = resolveMergedFlags(upstreamPF, customFlags)
			local t, tier = acquireTree(#srcOrPr <= 4096)
			local parsed = CompileParser.tryParse(srcOrPr, mergedFlags, nil, t)
			if parsed ~= nil then
				tree, treeTier = parsed, tier
			elseif tier ~= 0 then
				releasePooledTree(tier)
			end
		end
		if tree == nil then
			if ParserMod == nil then
				ParserMod = require("./Parser")
			end
			if poolB then
				local optL = if opts and opts.optimizationLevel ~= nil then opts.optimizationLevel else 1
				local tiL = if opts and opts.typeInfoLevel ~= nil then opts.typeInfoLevel else 0
				local allowDir = if opts then opts.allowDirectives ~= false else true
				local discardTypes = optL <= 1
					and tiL == 0
					and (
						not allowDir
						or (
							string.find(srcOrPr, "--!", 1, true) == nil
							and string.find(srcOrPr, "native", 1, true) == nil
						)
					)
				pr, usedParseScratch = (ParserMod :: any)._parseForCompile(
					srcOrPr,
					if opts then opts.parse else nil,
					discardTypes
				)
			else
				pr = ParserMod.parse(srcOrPr, if opts then opts.parse else nil)
			end
		end
	else
		pr = srcOrPr
	end
	if tree == nil then
		local parseErr = checkParseResultError(pr)
		if parseErr ~= nil then
			if usedParseScratch then
				(ParserMod :: any)._releaseCompileScratch()
			end
			return false, nil, parseErr, pr, 0
		end
		prFlags = pr.flags
		local t, tier = acquireTree(#pr.arena.nodes <= 512)
		tree, treeTier = CompileSyntax.fromParseResult(pr, t), tier
	end
	local enc, effOpts: any = if opts and bcbOpts ~= PROTO_BCB_OPTS then opts.encoder else nil, bcbOpts
	if opts ~= nil and opts.maxInstructions ~= nil then
		local sb, rp = if bcbOpts then bcbOpts.serializeBytes else true, if bcbOpts then bcbOpts.retainProto else false
		effOpts = { serializeBytes = sb, retainProto = rp, maxInstructions = opts.maxInstructions }
	end
	local bcbTier, bcb: BytecodeBuilder.BytecodeBuilderImpl = 0, nil :: any
	local wantSmallBcb = (tree :: CompileSyntax.CompileTree).nodeCount <= 512
	local bOwnerKey, bSlotKey =
		if wantSmallBcb then "sBcbOwner" else "lBcbOwner", if wantSmallBcb then "sBcb" else "lBcb"
	local bOwner = POOLS[bOwnerKey]
	local bcbInUse = bOwner ~= nil and coroutine.status(bOwner) ~= "dead"
	if poolB and not bcbInUse then
		POOLS[bOwnerKey], bcbTier = curCo, if wantSmallBcb then 1 else 2
		if POOLS[bSlotKey] ~= nil then
			POOLS[bSlotKey]:reset(enc, effOpts)
			bcb = POOLS[bSlotKey]
		else
			local okBcb, resBcb: any = pcall(BytecodeBuilder.new, enc, nil, effOpts)
			if not okBcb then
				releasePooledBcb(bcbTier)
				if treeTier ~= 0 then
					releasePooledTree(treeTier)
				end
				if usedParseScratch then
					(ParserMod :: any)._releaseCompileScratch()
				end
				error(resBcb, 0)
			end
			local newBcb = resBcb :: BytecodeBuilder.BytecodeBuilderImpl
			POOLS[bSlotKey] = newBcb
			bcb = newBcb
		end
	else
		local okBcb, resBcb: any = pcall(BytecodeBuilder.new, enc, nil, effOpts)
		if not okBcb then
			if treeTier ~= 0 then
				releasePooledTree(treeTier)
			end
			if usedParseScratch then
				(ParserMod :: any)._releaseCompileScratch()
			end
			error(resBcb, 0)
		end
		bcb = resBcb :: BytecodeBuilder.BytecodeBuilderImpl
	end
	bcb.flags = if mergedFlags ~= nil then mergedFlags else resolveMergedFlags(prFlags, customFlags) :: any
	if
		activeCtx ~= nil
		and activeCtxOwner ~= nil
		and activeCtxOwner ~= curCo
		and coroutine.status(activeCtxOwner) ~= "dead"
	then
		if bcbTier ~= 0 then
			releasePooledBcb(bcbTier)
		end
		if treeTier ~= 0 then
			releasePooledTree(treeTier)
		end
		if usedParseScratch then
			(ParserMod :: any)._releaseCompileScratch()
		end
		CallerError.throw("Concurrent interleaved compilation across yielding coroutines is not supported", 2)
	end
	local prevActiveCtx, prevCreatedCtx = activeCtx, lastCreatedCtx
	local compileTree = tree :: CompileSyntax.CompileTree
	lastCreatedCtx = nil
	local ok, err = (pcall :: any)(runCompileStep, bcb, compileTree, opts, bcbOpts)
	local ctx = lastCreatedCtx
	lastCreatedCtx = prevCreatedCtx
	if ctx ~= nil then
		releaseCompilerCtx(ctx, prevActiveCtx)
	else
		setActiveCtx(prevActiveCtx)
	end
	if treeTier ~= 0 then
		releasePooledTree(treeTier)
	end
	if usedParseScratch then
		(ParserMod :: any)._releaseCompileScratch()
	end
	if not ok then
		if bcbTier ~= 0 then
			releasePooledBcb(bcbTier)
		end
		if type(err) == "table" and (err :: any).compileError then
			return false, nil, err, pr, 0
		end
		error(err, 0)
	end
	return true, bcb, nil, pr, bcbTier
end
local function compile(source: string | PublicTypes.ParseResult, options: CompileOptions?): (string?, string?)
	local ok, bcb, errObj, _, bcbTier = compileWith(source, options, nil, nil, true)
	if not ok then
		return nil, string.format(":%d: %s", errObj.line, errObj.message)
	end
	local bc: string = bcb.bytecode
	local finalized: boolean = bcb.finalized == true and bcb.serializeBytes == true and #bc > 0
	if bcbTier ~= 0 then
		releasePooledBcb(bcbTier)
	end
	if not finalized then
		error("bytecode is not finalized", 0)
	end
	return bc, nil
end
local function formatCompileDiagnostic(self: any, diagnostic: PublicTypes.Diagnostic): string
	if type(self) ~= "table" then
		CallerError.throw("CompileResult:formatDiagnostic expects a CompileResult", 2)
	end
	local pr: any = self.parseResult
	if type(pr) == "table" and type(pr.formatDiagnostic) == "function" then
		return (pr.formatDiagnostic :: (any, PublicTypes.Diagnostic) -> string)(pr, diagnostic)
	end
	if type(diagnostic) ~= "table" or type(diagnostic.message) ~= "string" then
		CallerError.throw("formatDiagnostic expects a Diagnostic table", 2)
	end
	return diagnostic.message
end
local function formatCompileDiagnostics(self: any): string
	if type(self) ~= "table" then
		CallerError.throw("CompileResult:formatDiagnostics expects a CompileResult", 2)
	end
	local diags = self.diagnostics
	if type(diags) ~= "table" or #diags == 0 then
		return ""
	end
	local parts = table.create(#diags)
	for i = 1, #diags do
		parts[i] = formatCompileDiagnostic(self, diags[i])
	end
	return table.concat(parts, "\n\n")
end
local COMPILE_RESULT_MT = table.freeze({
	__index = table.freeze({
		formatDiagnostic = formatCompileDiagnostic,
		formatDiagnostics = formatCompileDiagnostics,
	}),
})
local function compileResult(source: string | PublicTypes.ParseResult, options: CompileOptions?): CompileResult
	local bOpts = if options ~= nil and options.encoder ~= nil then RESULT_ENC_OPTS else RESULT_BCB_OPTS
	local ok, bcb, errObj, pr = compileWith(source, options, bOpts)
	if not ok then
		local errMsg, isParse = string.format(":%d: %s", errObj.line, errObj.message), errObj.status == "parseError"
		local code: "compile" | "limit" | "syntax" = if not isParse
			then (if errObj.limit then "limit" else "compile")
			elseif type(pr) == "table" and pr.status == "limit" then "limit"
			else "syntax"
		local hasD = isParse and type(pr) == "table" and type(pr.diagnostics) == "table" and #pr.diagnostics > 0
		local rawS, rawF = errObj.start, errObj.finish
		local dStart: number, dFinish: number
		if type(rawS) == "number" and type(rawF) == "number" then
			dStart, dFinish = rawS, rawF
		else
			local srcLen = if type(pr) == "table" and type(pr.source) == "string" then #pr.source else 0
			local lineIdx = math.max(1, if type(errObj.line) == "number" then math.floor(errObj.line) else 1)
			local lineStart = if type(pr) == "table" and type(pr.lineStarts) == "table"
				then pr.lineStarts[lineIdx]
				else nil
			local fallback = math.clamp(if type(lineStart) == "number" then lineStart else 0, 0, srcLen)
			dStart = if type(rawS) == "number" then rawS else fallback
			dFinish = if type(rawF) == "number" then rawF else dStart
		end
		local d0: PublicTypes.Diagnostic = { start = dStart, finish = dFinish, message = errObj.message, code = code }
		local diags: { PublicTypes.Diagnostic } = if hasD then pr.diagnostics else { d0 }
		local st: "parseError" | "compileError" = if isParse then "parseError" else "compileError"
		return (
			setmetatable({
				status = st,
				bytecode = nil,
				error = errMsg,
				diagnostics = diags,
				parseResult = pr,
			}, COMPILE_RESULT_MT) :: any
		) :: CompileResult
	end
	local bdr = (bcb :: unknown) :: PublicTypes.BytecodeBuilder
	return (
		setmetatable({
			status = "ok",
			bytecode = bcb:getBytecode(),
			builder = bdr,
			diagnostics = {},
			parseResult = pr,
		}, COMPILE_RESULT_MT) :: any
	) :: CompileResult
end
local function compileProto(
	source: string | PublicTypes.ParseResult,
	options: CompileProtoOptions?
): (PublicTypes.ProtoModule?, string?)
	local rawOpts: CompileOptions? = options :: any
	validateInput(source, rawOpts)
	if rawOpts ~= nil and rawOpts.encoder ~= nil then
		CallerError.throw(
			"Invalid CompileOptions.encoder: compileProto returns canonical ProtoModule IR; use compile() for encoded binary bytecode",
			2
		)
	end
	local ok, bcb, errObj, _, bcbTier = compileWith(source, rawOpts, PROTO_BCB_OPTS, true, true)
	if not ok then
		return nil, string.format(":%d: %s", errObj.line, errObj.message)
	end
	local okMod, modOrErr = pcall(bcb.toProtoModule, bcb)
	if bcbTier ~= 0 then
		releasePooledBcb(bcbTier)
	end
	if not okMod then
		error(modOrErr, 0)
	end
	return modOrErr, nil
end

return table.freeze({
	--[[
	Default Luau 0.750 compiler flags, overridable per call through `CompileOptions.flags`.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#optimization-directives-host-callbacks)
	]]
	CompilerFlags = CompilerFlags,
	--[[
	Compiles Luau source or a `ParseResult` into binary bytecode, returning `(bytecode, nil)` or `(nil, err)`.

	```luau
	local Ouro = require("./ouro")

	local bytecode = assert(Ouro.Compiler.compile("return 20 + 22", { optimizationLevel = 2 }))
	assert(#bytecode > 0)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling)
	]]
	compile = compile,
	--[[
	Compiles Luau source or a `ParseResult` and returns a structured `CompileResult` containing status, bytecode, diagnostics, and an optional `BytecodeBuilder`.

	```luau
	local Ouro = require("./ouro")

	local res = Ouro.Compiler.compileResult("local x = 1; return x", { optimizationLevel = 2 })
	assert(res.status == "ok" and res.builder ~= nil)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#compiling-from-an-arena-inspecting-ir)
	]]
	compileResult = compileResult,
	--[[
	Compiles Luau source or a `ParseResult` directly into an in-memory `ProtoModule` without binary serialization, returning `(protoModule, nil)` or `(nil, err)`.
	Throws if `CompileOptions.encoder` is provided because `ProtoModule` represents unencoded IR.

	```luau
	local Ouro = require("./ouro")

	local mod = assert(Ouro.Compiler.compileProto("return 20 + 22"))
	local fn = assert(Ouro.VM.loadProto(mod))
	assert(fn() == 42)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#compiling-from-an-arena-inspecting-ir)
	]]
	compileProto = compileProto,
})
