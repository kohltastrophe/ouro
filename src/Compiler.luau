--!strict
--!optimize 2
--!native
--[[
Luau 0.749 bytecode compiler lowering Ouro `ParseResult` arenas or Luau source strings across optimization levels `0`–`2` (`Ouro.Compiler`).
Supports constant folding, builtin fastcalls, function inlining, compiler remarks, and in-memory `ProtoModule` emission.

```luau
local Ouro = require("./ouro")

local bytecode = assert(Ouro.Compiler.compile("return 20 + 22", { optimizationLevel = 2 }))
assert(#bytecode > 0)
```

[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling)
]]
-- Luau 0.749 Compiler.cpp port.
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local Arena = require("./Arena")
local BytecodeBuilder = require("./BytecodeBuilder")
local BytecodeDefs = require("./BytecodeDefs")
local CallerError = require("./CallerError")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerExpr = require("./CompilerExpr")
local CompilerFolding = require("./CompilerFolding")
local Diagnostics = require("./Diagnostics")
local Profiles = require("./Profiles")
local Suggest = require("./Suggest")
local PublicTypes = require("./Types")

CallerError.registerSource()

local K, OP, Types, ProtoFlags, CompilerFlags =
	Arena.Kinds, BytecodeDefs.Opcodes, BytecodeDefs.Types, BytecodeDefs.ProtoFlags, BytecodeDefs.CompilerFlags
local CT, TERM_K = CompilerBuiltins.ConstantType, CompilerFolding.TERM_K
local bcbEmitABC, bcbEmitAD, bcbEmitAux, bcbEmitLabel =
	BytecodeBuilder.emitABC, BytecodeBuilder.emitAD, BytecodeBuilder.emitAux, BytecodeBuilder.emitLabel
local bcbAddConstNum, bcbAddConstStr = BytecodeBuilder.addConstantNumber, BytecodeBuilder.addConstantString
local TABLE_HASH, FREEZE_HASH = BytecodeBuilder.getStringHash("table"), BytecodeBuilder.getStringHash("freeze")
local kMaxReg, kMaxUpval, kMaxLocal, kMaxInsn = 255, 200, 200, 1_000_000_000
local kInvalidReg, kDefaultAllocPc, kInvalidUpval, LV_LOC, LV_IDXN, LV_IDXE = 255, 0xffffffff, -1, 1, 4, 6
local ReturnKind = { None = 0, Expression = 1, Parameter = 2, Local = 3, Unknown = 4 }
local CONST_LIM = "Exceeded constant limit; simplify the code to compile"
local JUMP_LIM = "Exceeded jump distance limit; simplify the code to compile"
local K_Blk, K_SLoc, K_SIf, K_SAsgn = K.AstStatBlock, K.AstStatLocal, K.AstStatIf, K.AstStatAssign
local K_SExpr, K_SRet, K_SCAsgn, K_SFor = K.AstStatExpr, K.AstStatReturn, K.AstStatCompoundAssign, K.AstStatFor
local K_Brk, K_Cont, K_LFunc, K_Func = K.AstStatBreak, K.AstStatContinue, K.AstStatLocalFunction, K.AstStatFunction
local K_ForIn, K_Whl, K_Rep, K_TAlias = K.AstStatForIn, K.AstStatWhile, K.AstStatRepeat, K.AstStatTypeAlias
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
type CompileResult = PublicTypes.CompileResult
--- @ignore
type Ctx = CompilerExpr.CompilerCtx

local activeCtx: Ctx? = nil
local cNodes: { any }, cKinds: { number }, cStarts: { number }, cFinishes: { number }
local cLf: { number }, cLc: { number }, cLv: { any }, cBc: any
local cCT: { [number]: number }, cCV: { [number]: any }, cLA: { [number]: boolean }, cLR: { [number]: number }
local cBind: { any }, cSym: { string }
local function setActiveCtx(ctx: Ctx?)
	activeCtx = ctx
	CompilerExpr.setActiveCtx(ctx)
	if ctx ~= nil then
		cNodes, cKinds, cStarts, cFinishes = ctx.nodes, ctx.kinds, ctx.starts, ctx.finishes
		cLf, cLc, cLv, cBc = ctx.listFirsts, ctx.listCounts, ctx.listValues, ctx.bytecode
		cCT, cCV, cLA, cLR = ctx.constTypes, ctx.constVals, ctx.localAllocated, ctx.localReg
		cBind, cSym = ctx.bindings, ctx.symbols
	else
		local n: any = nil
		cNodes, cKinds, cStarts, cFinishes, cLf, cLc, cLv, cBc = n, n, n, n, n, n, n, n
		cCT, cCV, cLA, cLR, cBind, cSym = n, n, n, n, n, n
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
local MAIN_NODE_TMPL: any = { kind = K.AstExprFunction, vararg = true }
for k in
	string.gmatch(
		"attributes generics genericPacks self args varargAnnotation functionDepth debugname returnAnnotation",
		"%S+"
	)
do
	MAIN_NODE_TMPL[k] = 0
end
table.freeze(MAIN_NODE_TMPL)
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
	bcbEmitABC(cBc, op, a, b, c)
	bcbEmitAux(cBc, aux)
end
local function listSpan(id: number): (number, number)
	return if id ~= 0 then cLf[id] else 0, if id ~= 0 then cLc[id] else 0
end
local function hasAttribute(arena: any, attrs: number, target: string): boolean
	return attrs ~= 0 and Arena.listHasProp(arena, attrs, "type", target)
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
	local n = if id == ctx.currentFunctionId then (ctx.currentFunctionNode or cNodes[id]) else cNodes[id]
	return raiseCompileError(ctx, if n then n.start else 0, if n then n.finish else 0, msg)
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
	local b, uid = cBind[lid], #ctx.upvals
	if uid >= kMaxUpval then
		errOutOf(ctx, b.start, b.finish, "upvalue", cSym[b.name], kMaxUpval)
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
	local fn = if ctx.currentFunctionId ~= 0 then (ctx.currentFunctionNode or cNodes[ctx.currentFunctionId]) else nil
	return fn ~= nil and fn.functionDepth == 0 and ctx.blockDepth == 0 and ctx.loopDepth == 0
end
local function checkExportedLocal(ctx: Ctx, lid: number, s: number, f: number)
	if cBind[lid] and cBind[lid].isExported and not atTopLevel(ctx) then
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
		local b = cBind[lid]
		errOutOf(ctx, b.start, b.finish, "local", cSym[b.name], kMaxLocal)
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
		local lf = if lu == 0 then -1 else cFinishes[lu]
		ctx.blockLiveCount, ctx.blockLiveLocalIds[lc], ctx.blockLiveStackIdx[lc], ctx.blockLiveFinishes[lc] =
			lc, lid, stackIdx, lf
		ctx.curBlockMinFinish = math.min(ctx.curBlockMinFinish, lf)
	end
end
local function recDbgLoc(ctx: Ctx, lid: number, reg: number, dpc: number, apc: number, isArg: boolean, epc: number)
	if ctx.debugLevel >= 2 then
		cBc:pushDebugLocal(cSym[cBind[lid].name], reg, dpc, epc)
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
	if fc == 0 or cBind[lid].isExported or ctx.vars.owner[lid] == nil or ctx.localCaptured[lid] then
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
	local statStart = cStarts[beforeStatId]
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
local function setDebugLine(ctx: Ctx, offs: { number }, id: number)
	if ctx.debugLevel >= 1 and id ~= 0 and offs[id] ~= nil then
		setDebugLineOffset(ctx, offs[id])
	end
end
local function getExprLocal(ctx: Ctx, id: number): number
	local k = cKinds[id]
	if k == K.AstExprLocal then
		return id
	end
	return if k == K.AstExprGroup or k == K.AstExprTypeAssertion
		then CompilerFolding.unwrapExprOfType(ctx.arena, id, K.AstExprLocal)
		else 0
end
local function getExprLocalReg(ctx: Ctx, id: number): number
	local eid = getExprLocal(ctx, id)
	return if eid ~= 0 and cLA[cNodes[eid]["local"]] then cLR[cNodes[eid]["local"]] else -1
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
	local sym = cBind[lid].name
	local name = cSym[sym]
	local cid = bcbAddConstStr(cBc, name)
	if cid < 0 then
		if errId then
			raiseErrNode(ctx, errId, CONST_LIM)
		end
		raiseCompileError(ctx, cBind[lid].start, cBind[lid].finish, CONST_LIM)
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
	local bf, bcCount = listSpan(cNodes[blkId].body)
	local term, po, pb, plc, pmf = false, enterBlockLive(ctx, blkId)
	for i = 0, bcCount - 1 do
		local sid = cLv[bf + i]
		popStatLocals(ctx, sid)
		compileStat(ctx, sid)
		if TERM_K[cKinds[sid]] and CompilerFolding.alwaysTerminates(ctx.arena, cCT, cCV, sid, tc) then
			term = true
			break
		end
	end
	leaveBlockLive(ctx, po, pb, plc, pmf)
	return term
end
local function singleStatKind(id: number, want: number): number
	local k = cKinds[id]
	if k == want then
		return id
	elseif k == K_Blk then
		local body = cNodes[id].body
		if body ~= 0 and cLc[body] == 1 and cKinds[cLv[cLf[body]]] == want then
			return cLv[cLf[body]]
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
local function compileStatIf(ctx: Ctx, sid: number, stat: any)
	local cond = stat.condition
	local cn = if cKinds[cond] == K.AstExprBinary then cNodes[cond] else nil
	local isAndF = cn ~= nil and cn.op == "And" and CompilerFolding.isConstantFalse(cCT, cCV, cn.right)
	if isAndF or CompilerFolding.isConstantFalse(cCT, cCV, cond) then
		if isAndF then
			compileExprSide(ctx, cn.left)
		end
		if stat.elsebody ~= 0 then
			compileStat(ctx, stat.elsebody)
		end
		return
	end
	local tc = if #ctx.inlineFrames == 0 and ctx.trialDepth == 0 then ctx.alwaysTermCache else nil
	if ctx.flagExpIfLocal and stat.conditionLocal and stat.conditionLocal ~= 0 then
		local thenTerm = CompilerFolding.alwaysTerminates(ctx.arena, cCT, cCV, stat.thenbody, tc)
		local skipE, oldL, oldTop = CompilerFolding.isConstantTrue(cCT, cCV, cond), #ctx.localStack, ctx.regTop
		local reg, apc = allocReg(ctx, sid, 1), cBc.insnCount
		compileExpr(ctx, cond, reg, true)
		pushLocal(ctx, stat.conditionLocal, reg, apc)
		local ej = if skipE then 0 else emitJump(OP.LOP_JUMPIFNOT, reg)
		compileStat(ctx, stat.thenbody)
		if not thenTerm then
			closeLocals(ctx, oldL)
		end
		popLocals(ctx, oldL)
		ctx.regTop = oldTop
		if not skipE then
			emitIfElseTail(ctx, sid, stat.elsebody, thenTerm, ej)
		end
		return
	end
	if stat.elsebody == 0 and ctx.loopDepth > 0 then
		local ld = ctx.loopDepth
		local isBrk = singleStatKind(stat.thenbody, K_Brk) ~= 0 and not areLocalsCaptured(ctx, ctx.loopLocalOffsets[ld])
		local contId = if not isBrk and cKinds[stat.thenbody] == K_Blk then singleStatKind(stat.thenbody, K_Cont) else 0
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
	compileStat(ctx, stat.thenbody)
	local thenTerm = stat.elsebody ~= 0
		and #ej > 0
		and CompilerFolding.alwaysTerminates(ctx.arena, cCT, cCV, stat.thenbody, tc)
	emitIfElseTail(ctx, sid, stat.elsebody, thenTerm, ej)
	pushPool(ctx.jumpListPool, ej)
end
local function compileStatWhile(ctx: Ctx, sid: number, stat: any)
	if CompilerFolding.isConstantFalse(cCT, cCV, stat.condition) then
		return
	end
	local oldTop, oldL, oldJ, ld = ctx.regTop, pushLoopFrame(ctx)
	local isWL = ctx.flagExpWhileLocal and stat.conditionLocal and stat.conditionLocal ~= 0
	local loopL, exitJ, ej: any = 0, -1, nil
	if isWL then
		local reg, apc = allocReg(ctx, sid, 1), cBc.insnCount
		loopL = bcbEmitLabel(cBc)
		compileExpr(ctx, stat.condition, reg, true)
		pushLocal(ctx, stat.conditionLocal, reg, apc)
		exitJ = emitJump(OP.LOP_JUMPIFNOT, reg)
	else
		loopL, ej = bcbEmitLabel(cBc), popPool(ctx.jumpListPool)
		compileConditionValue(ctx, stat.condition, nil, ej, false)
	end
	compileStat(ctx, stat.body)
	if isWL then
		closeAndPop(ctx, oldL)
	end
	setDebugLine(ctx, cStarts, stat.condition)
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
	local bf, bcCount = listSpan(cNodes[bodyId].body)
	local defined: { [number]: boolean }, badLoc = {}, 0
	for i = startIdx, bcCount - 1 do
		local sid = cLv[bf + i]
		local stk, st = cKinds[sid], cNodes[sid]
		if stk == K_SLoc and st.vars ~= 0 then
			for j = cLf[st.vars], cLf[st.vars] + cLc[st.vars] - 1 do
				defined[cLv[j]] = true
			end
		elseif stk == K_LFunc then
			defined[st.name] = true
		elseif stk == K.AstStatClass and st.declModifier ~= "None" then
			defined[st.localName] = true
		end
	end
	CompilerBuiltins.walkAst(ctx.arena, condId, function(id, k, n)
		if k == K.AstExprLocal then
			if not n.upvalue and defined[n["local"]] then
				badLoc = n["local"]
				return true
			end
			return false
		elseif k == K.AstExprFunction then
			local f = ctx.functions[id]
			if f then
				for _, uv in f.upvals do
					if uv ~= kInvalidUpval and cBind[uv].functionDepth == n.functionDepth - 1 and defined[uv] then
						badLoc = uv
						return true
					end
				end
			end
			return false
		end
		return if k == K.AstStatClass or k == K.AstStatError then false else nil
	end)
	if badLoc ~= 0 then
		local fmt =
			"Local %s used in the repeat..until condition is undefined because continue statement on line %d jumps over it"
		raiseErrNode(ctx, condId, string.format(fmt, cSym[cBind[badLoc].name], getLine0(ctx, cNodes[contId].start) + 1))
	end
end
local function compileStatRepeat(ctx: Ctx, sid: number, stat: any)
	local oldTop, oldL, oldJ, ld = ctx.regTop, pushLoopFrame(ctx)
	local loopL, bf, bcCount = bcbEmitLabel(cBc), listSpan(cNodes[stat.body].body)
	local contVal, condL, po, pb, plc, pmf = false, 0, enterBlockLive(ctx, stat.body)
	for i = 0, bcCount - 1 do
		local st = cLv[bf + i]
		popStatLocals(ctx, st)
		compileStat(ctx, st)
		if ctx.loopContinueUsed[ld] == 0 then
			ctx.loopLocalOffsetsContinue[ld] = #ctx.localStack
		elseif not contVal then
			validateContinueUntil(ctx, ctx.loopContinueUsed[ld], stat.condition, stat.body, i + 1)
			contVal, condL = true, #ctx.localStack
		end
	end
	leaveBlockLive(ctx, po, pb, plc, pmf)
	if contVal then
		setDebugLine(ctx, cFinishes, cLv[bf + bcCount - 1])
		closeAndPop(ctx, condL)
	end
	local contLabel, endL = bcbEmitLabel(cBc), 0
	setDebugLine(ctx, cStarts, stat.condition)
	if CompilerFolding.isConstantTrue(cCT, cCV, stat.condition) then
		closeLocals(ctx, oldL)
		endL = bcbEmitLabel(cBc)
	else
		local sj = popPool(ctx.jumpListPool)
		compileConditionValue(ctx, stat.condition, nil, sj, true)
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
local function compileStatReturn(ctx: Ctx, sid: number, stat: any)
	local lf, lc = listSpan(stat.list)
	if lc >= 255 then
		raiseCompileError(ctx, stat.start, stat.finish, "Exceeded return count limit; simplify the code to compile")
	end
	local fn = ctx.currentFunctionNode
	if ctx.flags.LuauExportedTypesParticipateInScc and fn and fn.functionDepth == 0 and #ctx.inlineFrames == 0 then
		ctx.exports.hasModuleReturn = true
	end
	local oldTop, temp, consec, multRet = ctx.regTop, 0, false, false
	local reg0 = if lc > 0 then getExprLocalReg(ctx, cLv[lf]) else -1
	if reg0 >= 0 then
		temp, consec = reg0, true
		local prefix = 1
		for i = 1, lc - 1 do
			if getExprLocalReg(ctx, cLv[lf + i]) ~= temp + i then
				consec, prefix = false, i
				break
			end
		end
		if not consec and temp + prefix == ctx.regTop then
			local tail: { number }, allLoc = table.create(lc - prefix, 0), true
			for i = prefix, lc - 1 do
				local r = getExprLocalReg(ctx, cLv[lf + i])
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
	if not consec and lc == 1 and not isExprMultRet(ctx, cLv[lf]) then
		temp = compileExprAutoTemp(ctx, cLv[lf], allocReg(ctx, sid, 1))
	elseif not consec and lc > 0 then
		temp = allocReg(ctx, sid, lc)
		for i = 0, lc - 2 do
			compileExprTempTop(ctx, cLv[lf + i], temp + i)
		end
		multRet = compileExprTempMultRet(ctx, cLv[lf + lc - 1], temp + lc - 1)
	end
	closeLocals(ctx, 0)
	ctx.hasMultiRet = ctx.hasMultiRet or multRet
	bcbEmitABC(cBc, OP.LOP_RETURN, temp, if multRet then 0 else lc + 1, 0)
	ctx.regTop = oldTop
end
local function compileStatLocal(ctx: Ctx, sid: number, stat: any)
	local vf, vc = listSpan(stat.vars)
	local ef, ec = listSpan(stat.values)
	local optL, vars, fl = ctx.optimizationLevel, ctx.vars, ctx.flags
	if optL >= 1 and ec <= vc then
		local red, vconst = true, vars.constant
		local chkEx = ctx.flagExportValue and (not fl.LuauOptimizeExportTable or ctx.exports.exportedTableCid == -1)
		for i = 0, vc - 1 do
			local lid = cLv[vf + i]
			if not vconst[lid] or (chkEx and cBind[lid].isExported) then
				red = false
				break
			end
		end
		if red then
			return
		end
	end
	if optL >= 1 and vc == 1 and ec == 1 then
		local v0, e0 = cLv[vf], cLv[ef]
		local reId = getExprLocal(ctx, e0)
		if reId ~= 0 then
			local rlid, reg, vw = cNodes[reId]["local"], getExprLocalReg(ctx, reId), vars.written
			if reg >= 0 and not vw[v0] and not vw[rlid] and not cBind[v0].isExported and not cBind[rlid].isExported then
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
	compileExprListTemp(ctx, stat.values, regs, vc, true)
	local optEx = not fl.LuauOptimizeExportTable or ctx.exports.exportedTableCid == -1
	for i = 0, vc - 1 do
		local lid = cLv[vf + i]
		if ctx.flagExportValue and cBind[lid].isExported and (optEx or not vconst[lid]) then
			ensureExportTable(ctx, sid)
			emitExportSet(ctx, regs + i, getExportTableReg(ctx, sid), lid)
		else
			pushLocal(ctx, lid, regs + i, apc)
		end
	end
end
local function compileStatFor(ctx: Ctx, sid: number, stat: any)
	local oldTop, fl = ctx.regTop, ctx.flags
	local allC = ctx.optimizationLevel >= 2 and isConstant(ctx, stat.to) and isConstant(ctx, stat.from)
	if allC and (stat.step == 0 or isConstant(ctx, stat.step)) then
		local unroll = cachedUnrollFor or loadCompilerInline().tryCompileUnrolledFor
		if unroll(ctx, sid, fl.LuauCompileLoopUnrollThreshold, fl.LuauCompileLoopUnrollThresholdMaxBoost) then
			ctx.regTop = oldTop
			return
		end
	end
	local oldL, oldJ, ld = pushLoopFrame(ctx)
	local regs = allocReg(ctx, sid, 3)
	local varreg, apc = if ctx.vars.written[stat.var] then allocReg(ctx, sid, 1) else regs + 2, cBc.insnCount
	compileExpr(ctx, stat.from, regs + 2, true)
	compileExpr(ctx, stat.to, regs, true)
	if stat.step ~= 0 then
		compileExpr(ctx, stat.step, regs + 1, true)
	else
		bcbEmitAD(cBc, OP.LOP_LOADN, regs + 1, 1)
	end
	local forL, loopL = emitJump(OP.LOP_FORNPREP, regs), bcbEmitLabel(cBc)
	if varreg ~= regs + 2 then
		bcbEmitABC(cBc, OP.LOP_MOVE, varreg, regs + 2, 0)
	end
	pushLocal(ctx, stat.var, varreg, apc)
	compileStat(ctx, stat.body)
	closeAndPop(ctx, oldL)
	setDebugLine(ctx, cStarts, sid)
	local contL, endL = emitJump(OP.LOP_FORNLOOP, regs), bcbEmitLabel(cBc)
	patchJump(ctx, sid, forL, endL)
	patchJump(ctx, sid, contL, loopL)
	endLoop(ctx, sid, oldJ, endL, contL, ld, oldTop)
end
local function compileStatForIn(ctx: Ctx, sid: number, stat: any)
	local oldTop, oldL, oldJ, ld = ctx.regTop, pushLoopFrame(ctx)
	local vf, vc = listSpan(stat.vars)
	local ef, ec = listSpan(stat.values)
	local regs = allocReg(ctx, sid, 3)
	compileExprListTemp(ctx, stat.values, regs, 3, true)
	local vars, apc, skipOp = allocReg(ctx, sid, math.max(vc, 2)), cBc.insnCount, OP.LOP_FORGPREP
	if ctx.optimizationLevel >= 1 and vc <= 2 then
		if ec == 1 and cKinds[cLv[ef]] == K.AstExprCall then
			local bo, bm = CompilerBuiltins.getBuiltin(cNodes[cLv[ef]].func, ctx.arena, ctx.globals, ctx.vars)
			if bo == nil and (bm == "ipairs" or bm == "pairs") then
				skipOp = if bm == "ipairs" then OP.LOP_FORGPREP_INEXT else OP.LOP_FORGPREP_NEXT
			end
		elseif ec == 2 and not ctx.getfenvUsed and not ctx.setfenvUsed then
			local bo, bm = CompilerBuiltins.getBuiltin(cLv[ef], ctx.arena, ctx.globals, ctx.vars)
			skipOp = if bo == nil and bm == "next" then OP.LOP_FORGPREP_NEXT else skipOp
		end
	end
	local skipL, loopL = emitJump(skipOp, regs), bcbEmitLabel(cBc)
	for i = 0, vc - 1 do
		pushLocal(ctx, cLv[vf + i], vars + i, apc)
	end
	compileStat(ctx, stat.body)
	closeAndPop(ctx, oldL)
	setDebugLine(ctx, cStarts, sid)
	local contL = emitJump(OP.LOP_FORGLOOP, regs)
	bcbEmitAux(cBc, bit32.bor(if skipOp == OP.LOP_FORGPREP_INEXT then 0x80000000 else 0, vc))
	local endL = bcbEmitLabel(cBc)
	patchJump(ctx, sid, skipL, contL)
	patchJump(ctx, sid, contL, loopL)
	endLoop(ctx, sid, oldJ, endL, contL, ld, oldTop)
end
local function markConflict(_ctx: Ctx, _id: number, n: any, assigned: any, conflict: any): boolean
	local lid = n["local"]
	if cLA[lid] and assigned[cLR[lid]] then
		conflict[cLR[lid]] = true
	end
	return false
end
local function compileStatAssign(ctx: Ctx, sid: number, stat: any)
	local oldTop = ctx.regTop
	local vf, vc = listSpan(stat.vars)
	local ef, ec = listSpan(stat.values)
	if vc == 1 and ec == 1 then
		local v0, e0 = cLv[vf], cLv[ef]
		local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, v0)
		if lk == LV_LOC then
			compileExpr(ctx, e0, lr)
		else
			local reg = compileExprAuto(ctx, e0)
			setDebugLine(ctx, cStarts, v0)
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
		local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, cLv[vf + i - 1])
		lvs[i], cRegs[i], vRegs[i] = { lk, lr, la, lkey, lst, lfi }, kInvalidReg, kInvalidReg
	end
	for i = 1, vc do
		if lvs[i][1] == LV_LOC then
			if i <= ec then
				visitLoc(ctx, cLv[ef + i - 1], markConflict, assigned, conflict, false)
			end
			assigned[lvs[i][2]] = true
		end
	end
	for i = 1, ec do
		if i > vc or lvs[i][1] ~= LV_LOC then
			visitLoc(ctx, cLv[ef + i - 1], markConflict, assigned, conflict, false)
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
		local valId, v = cLv[ef + i], lvs[i + 1]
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
		compileExprSide(ctx, cLv[ef + i])
	end
	for i = 1, vc do
		local v = lvs[i]
		if v[1] ~= LV_LOC then
			setDebugLineOffset(ctx, v[5])
			compileLValueUseUnboxed(ctx, v[1], v[2], v[3], v[4], v[5], v[6], vRegs[i], true, cLv[vf + i - 1])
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
local function compileStatCompoundAssign(ctx: Ctx, sid: number, stat: any)
	local oldTop = ctx.regTop
	local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, stat.var)
	local target, op = if lk == LV_LOC then lr else allocReg(ctx, sid, 1), stat.op
	if BIN_ARITH[op] ~= nil then
		if lk ~= LV_LOC then
			compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, target, false, stat.var)
		end
		local rc = if cCT[stat.value] == CT.Number then bcbAddConstNum(cBc, cCV[stat.value] :: number) else -1
		if cCT[stat.value] == CT.Number then
			checkConstantNode(ctx, rc, stat.value)
		end
		if rc >= 0 and rc <= 255 then
			bcbEmitABC(cBc, BIN_ARITHK[op], target, target, rc)
		else
			local rr = compileExprAuto(ctx, stat.value)
			bcbEmitABC(cBc, BIN_ARITH[op], target, target, rr)
			if lk ~= LV_LOC then
				hintTempType(ctx, stat.var, target, Types.LBC_TYPE_NUMBER, 1, false)
			end
			hintTempType(ctx, stat.value, rr, Types.LBC_TYPE_NUMBER, 1, true)
		end
	elseif op == "Concat" then
		local args = popPool(ctx.concatPool)
		args[1] = stat.value
		unrollConcats(ctx, args)
		local argc = #args
		local regs = allocReg(ctx, sid, 1 + argc)
		compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, regs, false, stat.var)
		for i = 1, argc do
			compileExprTempTop(ctx, args[i], regs + i)
		end
		pushPool(ctx.concatPool, args)
		bcbEmitABC(cBc, OP.LOP_CONCAT, target, regs, regs + argc)
	else
		error("Unexpected compound assignment operation")
	end
	if lk ~= LV_LOC then
		compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, target, true, stat.var)
	end
	ctx.regTop = oldTop
end

local STAT_FN: { [number]: (Ctx, number, any) -> () } = table.create(64) :: any
STAT_FN[K_SIf], STAT_FN[K_SAsgn], STAT_FN[K_SCAsgn], STAT_FN[K_SFor] =
	compileStatIf, compileStatAssign, compileStatCompoundAssign, compileStatFor
STAT_FN[K_ForIn], STAT_FN[K_Whl], STAT_FN[K_Rep] = compileStatForIn, compileStatWhile, compileStatRepeat
table.freeze(STAT_FN)
local IGN_STAT: { [number]: boolean } = table.freeze({
	[K.AstStatTypeFunction] = true,
	[K.AstStatDeclareGlobal] = true,
	[K.AstStatDeclareFunction] = true,
	[K.AstStatDeclareExternType] = true,
})
function compileStat(ctx: Ctx, id: number)
	local n, k = cNodes[id], cKinds[id]
	setDebugLineOffset(ctx, n.start)
	if ctx.coverageLevel >= 1 and k ~= K_Blk and k ~= K_TAlias then
		bcbEmitABC(cBc, OP.LOP_COVERAGE, 0, 0, 0)
	end
	local fn = STAT_FN[k]
	if fn ~= nil then
		fn(ctx, id, n)
	elseif k == K_Blk then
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
	elseif k == K_SLoc then
		if ctx.flagExportValue and n.vars ~= 0 then
			for i = cLf[n.vars], cLf[n.vars] + cLc[n.vars] - 1 do
				checkExportedLocal(ctx, cLv[i], n.start, n.finish)
			end
		end
		compileStatLocal(ctx, id, n)
	elseif k == K_SExpr then
		if cKinds[n.expr] == K.AstExprCall then
			compileExprCall(ctx, n.expr, ctx.regTop, 0)
		else
			compileExprSide(ctx, n.expr)
		end
	elseif k == K_SRet then
		if ctx.optimizationLevel >= 2 and #ctx.inlineFrames > 0 then
			setDebugLine(ctx, cStarts, id)
			local frame = ctx.inlineFrames[#ctx.inlineFrames]
			compileExprListTemp(ctx, n.list, frame.target, frame.targetCount, false)
			closeLocals(ctx, frame.oldLocals)
			frame.returnJumps[#frame.returnJumps + 1] = emitJump(OP.LOP_JUMP, 0)
		else
			compileStatReturn(ctx, id, n)
		end
	elseif k == K_LFunc then
		if ctx.flagExportValue and not ctx.flags.LuauOptimizeExportTable and cBind[n.name].isExported then
			checkExportedLocal(ctx, n.name, n.start, n.finish)
			ensureExportTable(ctx, id)
			local oldTop, var = ctx.regTop, allocReg(ctx, id, 1)
			compileExprFunction(ctx, n.func, var)
			emitExportSet(ctx, var, getExportTableReg(ctx, id), n.name)
			ctx.regTop = oldTop
		else
			local reused, var = tryReuseLocalReg(ctx, n.name)
			var = if reused then var else allocReg(ctx, id, 1)
			pushLocal(ctx, n.name, var, kDefaultAllocPc)
			compileExprFunction(ctx, n.func, var)
			ctx.localDebugPc[n.name] = if ctx.recordDebug then cBc.insnCount else ctx.localDebugPc[n.name]
		end
	elseif k == K_Func then
		local reg = getExprLocalReg(ctx, n.name)
		if reg >= 0 then
			compileExpr(ctx, n.func, reg)
		else
			local oldTop, temp = ctx.regTop, allocReg(ctx, id, 1)
			compileExpr(ctx, n.func, temp, true)
			local lk, lr, la, lkey, lst, lfi = compileLValueUnboxed(ctx, n.name)
			compileLValueUseUnboxed(ctx, lk, lr, la, lkey, lst, lfi, temp, true, n.name)
			ctx.regTop = oldTop
		end
	elseif k == K_Brk or k == K_Cont then
		local ld, isCont = ctx.loopDepth, k == K_Cont
		ctx.loopContinueUsed[ld] = if isCont and ctx.loopContinueUsed[ld] == 0 then id else ctx.loopContinueUsed[ld]
		closeLocals(ctx, if isCont then ctx.loopLocalOffsetsContinue[ld] else ctx.loopLocalOffsets[ld])
		local lj = ctx.loopJumpCount + 1
		ctx.loopJumpCount, ctx.loopJumpTypes[lj] = lj, if isCont then 1 else 0
		ctx.loopJumpLabels[lj] = emitJump(OP.LOP_JUMP, 0)
	elseif k == K_TAlias then
		if ctx.flags.LuauExportedTypesParticipateInScc and n.exported and atTopLevel(ctx) then
			ctx.exports.hasTypeExports = true
		end
	elseif ctx.flagDebugClasses and k == K.AstStatClass then
		getCompilerClass().compileClassDeclaration(ctx, id)
	elseif not IGN_STAT[k] then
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
SHARED_DEPS.patchSkipCOrThrow = function(c: Ctx, n: any, jl: number, tl: number)
	if not cBc:patchSkipC(jl, tl) then
		raiseCompileError(c, n.start, n.finish, JUMP_LIM)
	end
end
SHARED_DEPS.tryInlineCallExpr = function(c: Ctx, eid: number, e: any, t: number, tc: number, mr: boolean): boolean
	return c.optimizationLevel >= 2
		and (cachedTryInline or loadCompilerInline().tryInlineCallExpr)(c, eid, e, t, tc, mr)
end
SHARED_DEPS.computePrivateFieldInfo = function(c: Ctx, sym: number, s: number, f: number): (number, number, boolean)
	return getCompilerClass().computePrivateFieldInfo(c, sym, s, f)
end
SHARED_DEPS.compilePrivateFieldAccess = function(c: Ctx, e: any, t: number, sr: number, w: boolean?)
	getCompilerClass().compilePrivateFieldAccess(c, e, t, sr, w)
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

local retSt = { returnsOne = true, returnKind = ReturnKind.None, returnLocal = 0, funcArgFirst = 0, funcArgCount = 0 }
local function visitAnalyzeReturn(ctx: Ctx, id: number)
	if id == 0 then
		return
	end
	local n, k = cNodes[id], cKinds[id]
	if k == K_SRet then
		local f, cnt = listSpan(n.list)
		if cnt == 1 and not isExprMultRet(ctx, cLv[f]) then
			local elId, kind, locId = getExprLocal(ctx, cLv[f]), ReturnKind.Expression, 0
			if elId ~= 0 and not cNodes[elId].upvalue then
				kind, locId = ReturnKind.Local, cNodes[elId]["local"]
				for i = 0, retSt.funcArgCount - 1 do
					if cLv[retSt.funcArgFirst + i] == locId then
						kind = ReturnKind.Parameter
						break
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
	elseif k == K_Blk and n.body ~= 0 then
		for i = cLf[n.body], cLf[n.body] + cLc[n.body] - 1 do
			visitAnalyzeReturn(ctx, cLv[i])
		end
	elseif k == K_SIf then
		visitAnalyzeReturn(ctx, n.thenbody)
		visitAnalyzeReturn(ctx, n.elsebody)
	elseif k == K_Whl or k == K_Rep or k == K_SFor or k == K_ForIn then
		visitAnalyzeReturn(ctx, n.body)
	end
end

local function compileFunction(ctx: Ctx, funcId: number, protoflags: number, nodeOverride: any?): (number, number)
	local oldTop, func, fl, ex = ctx.regTop, nodeOverride or cNodes[funcId], ctx.flags, ctx.exports
	ctx.currentFunctionId, ctx.currentFunctionNode = funcId, func
	local sc, af, ac = if func.self ~= 0 then 1 else 0, listSpan(func.args)
	local fid = cBc:beginFunction(sc + ac, func.vararg)
	setDebugLineOffset(ctx, func.start)
	if ctx.flagExportValue and fl.LuauOptimizeExportTable and atTopLevel(ctx) and #ex.exportedVariables < 32 then
		local shape, length, hasConst, vars, ok = ctx.scratchTableShape, 0, false, ctx.vars, true
		for _, lid in ex.exportedVariables do
			if vars.owner[lid] == nil then
				raiseCompileError(
					ctx,
					cBind[lid].start,
					cBind[lid].finish,
					"Local does not have corresponding variable"
				)
			end
			local kcid = bcbAddConstStr(cBc, cSym[cBind[lid].name])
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
			local dn = if type(func.debugname) == "number" and func.debugname ~= 0 then cSym[func.debugname] else ""
			errOutOf(ctx, func.start, func.finish, "upvalue", dn, kMaxUpval)
		end
		for _ = 1, #classes do
			ctx.upvals[#ctx.upvals + 1] = kInvalidUpval
		end
	end
	if func.vararg then
		bcbEmitABC(cBc, OP.LOP_PREPVARARGS, sc + ac, 0, 0)
	end
	local args = allocReg(ctx, funcId, sc + ac)
	if func.self ~= 0 then
		pushLocal(ctx, func.self, args, kDefaultAllocPc)
	end
	for i = 0, ac - 1 do
		pushLocal(ctx, cLv[af + i], args + sc + i, kDefaultAllocPc)
	end
	ctx.argCount = #ctx.localStack
	local tc = if #ctx.inlineFrames == 0 and ctx.trialDepth == 0 then ctx.alwaysTermCache else nil
	local term = compileBlockBody(ctx, func.body, tc)
	local hasTypeOnly = fl.LuauExportedTypesParticipateInScc and ex.hasTypeExports and not ex.hasModuleReturn
	if ctx.flagExportValue and atTopLevel(ctx) and (not isExportsEmpty(ctx) or hasTypeOnly) then
		setDebugLine(ctx, cFinishes, func.body)
		compileExportTable(ctx)
	elseif not term then
		setDebugLine(ctx, cFinishes, func.body)
		closeLocals(ctx, 0)
		bcbEmitABC(cBc, OP.LOP_RETURN, 0, 1, 0)
	end
	cBc:setDebugFunctionLineDefined(getLine0(ctx, func.start) + 1)
	if ctx.debugLevel >= 1 and func.debugname and func.debugname ~= 0 then
		cBc:setDebugFunctionName(cSym[func.debugname])
	end
	if #ctx.upvals > 0 and (ctx.debugLevel >= 2 or ctx.typeInfoLevel >= 1) then
		local classes = if ctx.flagDebugClasses then ctx.enclosingClasses[funcId] else nil
		for i, l in ctx.upvals do
			if ctx.debugLevel >= 2 then
				local un = if l == kInvalidUpval
					then getCompilerClass().getClassNodeName(ctx, cNodes[classes[i]])
					else cSym[cBind[l].name]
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
		raiseCompileError(ctx, func.start, func.finish, JUMP_LIM)
	end
	if cBc.insnCount > kMaxInsn then
		local msg = "Exceeded function instruction limit; split the function into parts to compile"
		raiseCompileError(ctx, func.start, func.finish, msg)
	end
	if ctx.functionTypes[funcId] ~= nil then
		cBc:setFunctionTypeInfo(ctx.functionTypes[funcId])
	end
	local topD = func.functionDepth == 0
	local pfCold = if topD and not ctx.hasLoops then ProtoFlags.LPF_NATIVE_COLD else 0
	local pfNat = if ctx.allowDirectives and hasAttribute(ctx.arena, func.attributes, "Native")
		then ProtoFlags.LPF_NATIVE_FUNCTION
		else 0
	local pfExp = if topD and ((ctx.flagExportValue and not isExportsEmpty(ctx)) or hasTypeOnly)
		then ProtoFlags.LPF_USES_EXPORT
		else 0
	protoflags = bit32.bor(protoflags, pfCold, pfNat, pfExp)
	local isNoInl = fl.LuauNoInline and hasAttribute(ctx.arena, func.attributes, "NoInline")
	local noEnv = not ctx.getfenvUsed and not ctx.setfenvUsed
	local isInl = not ctx.hasMultiRet
		and noEnv
		and not (fl.LuauCompileRequireNoInline and ctx.hasRequire)
		and not isNoInl
	local hasCost, costLo, costHi = false, 0, 0
	if isInl and #ctx.upvals == 0 then
		protoflags = bit32.bor(protoflags, ProtoFlags.LPF_INLINABLE)
		costLo, costHi = (cachedModelCost or getCompilerTypes().modelCost)(ctx, func.body, func.args, 0, tc)
		hasCost = true
	end
	cBc:endFunction(ctx.stackSize, #ctx.upvals, protoflags, costLo, costHi)
	local f: any = { id = fid, upvals = if #ctx.upvals == 0 then EMPTY_UPVALS else table.clone(ctx.upvals) }
	f.costLo, f.costHi, f.stackSize, f.canInline, f.returnsOne = costLo, costHi, ctx.stackSize, false, false
	f.returnKind, f.returnLocal, f.returnLocalCaptured = ReturnKind.None, 0, false
	ctx.functions[funcId] = f
	if ctx.optimizationLevel >= 2 and not func.vararg and func.self == 0 and noEnv then
		f.canInline = not isNoInl
		ctx.hasInlineable = ctx.hasInlineable or f.canInline
		if not hasCost then
			f.costLo, f.costHi = (cachedModelCost or getCompilerTypes().modelCost)(ctx, func.body, func.args, 0, tc)
		end
		if CompilerFolding.alwaysTerminates(ctx.arena, cCT, cCV, func.body, tc) then
			retSt.returnsOne, retSt.returnKind, retSt.returnLocal = true, ReturnKind.None, 0
			retSt.funcArgFirst, retSt.funcArgCount = af, ac
			visitAnalyzeReturn(ctx, func.body)
			f.returnsOne, f.returnKind, f.returnLocal = retSt.returnsOne, retSt.returnKind, retSt.returnLocal
			f.returnLocalCaptured = retSt.returnLocal ~= 0 and ctx.localCaptured[retSt.returnLocal] == true
		end
	end
	table.clear(ctx.upvals)
	table.clear(ctx.upvalMap)
	table.clear(ctx.freeList)
	ctx.stackSize, ctx.blockLiveCount, ctx.curBlockOwner, ctx.curBlockBase = 0, 0, 0, 0
	ctx.curBlockMinFinish, ctx.argCount, ctx.hasLoops, ctx.hasMultiRet = math.huge, 0, false, false
	ctx.hasRequire, ctx.currentFunctionId, ctx.currentFunctionNode, ctx.regTop = false, 0, nil, oldTop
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
	"libraryMemberTypeCb:function libraryMemberConstantCb:function parseOptions:table allowDirectives:boolean dumpFlags:uint maxInstructions:posint encoder:enc flags:flags"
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
	elseif type(opts) ~= "table" then
		CallerError.throw("Invalid CompileOptions: expected table", 2)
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
			local ok = type(v) == "table"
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
			if type(v) ~= "table" then
				badOpt(k, "expected table")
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
local sharedCompilerCtx: Ctx?, compilerCtxBusy, DUMMY_EMPTY: any = nil, false, table.freeze({})
local S_NA = "constTypes constVals exprTypes builtins alwaysTermCache functions"
local S_BA =
	"localReg localAllocated localCaptured localReused localDebugPc localAllocPc locstantTypes locstantVals tableConstants localTypes"
local S_TB =
	"symbolHashes symbolStrRefs funcHasCalls funcReadTableLocal shareClosureCache shareClosureVisiting constTableFieldCache builtinInitVisited globals tableShapes userdataTypes functionTypes inlineBuiltins inlineBuiltinKeys inlineBuiltinOldVals inlineArgLocalIds inlineArgRegs inlineArgAllocPcs inlineArgInits inlineArgTypes inlineArgVals inlineFramePool localStack regCaptured upvals upvalMap enclosingClasses classPrivateFieldOffsets loopJumpTypes loopJumpLabels loopLocalOffsets loopLocalOffsetsContinue loopContinueUsed inlineFrames captureTypes captureData jumpListPool keyValMapPool concatPool assignScratchPool scratchKeyValOrder localUses freeList blockLiveLocalIds blockLiveStackIdx blockLiveFinishes"
local S_RF =
	"bytecode arena nodes kinds starts finishes listFirsts listCounts listValues bindings symbols symbolByName lineStarts opts flags"
local S_ZR =
	"trialDepth inlineBuiltinTop inlineArgTop regTop stackSize argCount currentFunctionId blockDepth activeLocals loopJumpCount loopDepth curBlockOwner curBlockBase blockLiveCount"
local S_FL =
	"getfenvUsed setfenvUsed hasTypeAliases hasClasses hasInlineable hasBuiltins foldedOnce hasLoops hasMultiRet hasRequire"
local CTX_NODE_ARR, CTX_BIND_ARR, CTX_TABLES = string.split(S_NA, " "), string.split(S_BA, " "), string.split(S_TB, " ")
local CTX_REFS, CTX_ZEROS, CTX_FALSES = string.split(S_RF, " "), string.split(S_ZR, " "), string.split(S_FL, " ")
local function createCompilerCtx(bytecode: any, pr: any, inputOpts: CompileOptions?): Ctx
	local arena: Arena.ArenaImpl, lineStarts = pr.arena, pr.lineStarts
	if not (pr :: any).lineStartsComplete then
		lineStarts = table.clone(lineStarts)
		local lc, cur = #lineStarts, lineStarts[#lineStarts] + 1
		while true do
			local at = string.find(pr.source, "\n", cur, true)
			if not at then
				break
			end
			lc, lineStarts[lc + 1], cur = lc + 1, at, at + 1
		end
	end
	local opts: CompileOptions = if inputOpts ~= nil then table.clone(inputOpts) else sharedDefaultOpts
	local optL, dbgL, tiL = opts.optimizationLevel or 1, opts.debugLevel or 1, opts.typeInfoLevel or 0
	local covL, vecP, allowDir, mainFlags =
		opts.coverageLevel or 0, opts.vectorPrecision or 0, opts.allowDirectives ~= false, 0
	if pr.hotcomments then
		for _, hc in pr.hotcomments do
			if hc.header and string.sub(hc.content, 1, 9) == "optimize " then
				local cl = math.clamp(tonumber(string.match(string.sub(hc.content, 10), "^%s*([+-]?%d+)")) or 0, 0, 2)
				optL = if allowDir then cl else math.min(optL, cl)
			elseif hc.header and hc.content == "native" and allowDir then
				mainFlags, optL, tiL = bit32.bor(mainFlags, ProtoFlags.LPF_NATIVE_MODULE), 2, 1
			end
		end
	end
	local fl: { [string]: any }, arenaSymMap = bytecode.flags, (arena :: any).symbolMap
	local symMap: { [string]: number } = arenaSymMap
	if symMap == nil then
		symMap = {}
		for idx, str in arena.symbols do
			symMap[str] = idx
		end
	end
	local useEx = fl.LuauExportValueSyntax == true
	local allocEx = useEx
		or fl.LuauOptimizeExportTable == true
		or fl.LuauExportedTypesParticipateInScc == true
		or fl.DebugLuauUserDefinedClasses == true
	local bindings = if useEx then table.clone(arena.bindings) else arena.bindings
	local symbols = if useEx then table.clone(arena.symbols) else arena.symbols
	if useEx and arenaSymMap ~= nil then
		symMap, arenaSymMap = table.clone(arenaSymMap), nil
	end
	local origBind = #bindings
	local expLid, nNodes, nBinds = if useEx then origBind + 1 else 0, #arena.nodes, origBind + (if useEx then 1 else 0)
	local c: any
	if not compilerCtxBusy and sharedCompilerCtx ~= nil then
		compilerCtxBusy, c = true, sharedCompilerCtx
	else
		compilerCtxBusy = true
		c = {
			nodeCap = 0,
			bindCap = 0,
			vars = CompilerFolding.createVariables(nBinds),
			inlineVarc = table.create(8, false),
		}
		c.exprChanges, c.localChanges =
			CompilerFolding.createChangeStack(false), CompilerFolding.createChangeStack(true)
		c.scratchTableShape =
			{ keys = table.create(32, 0), constants = table.create(32, -1), length = 0, hasConstants = false }
		for _, k in CTX_TABLES do
			c[k] = {}
		end
		sharedCompilerCtx = sharedCompilerCtx or c
	end
	if nNodes > c.nodeCap or c.constTypes == nil then
		c.nodeCap = math.max(nNodes, 64)
		for _, k in CTX_NODE_ARR do
			c[k] = table.create(c.nodeCap)
		end
	end
	if nBinds > c.bindCap or c.localReg == nil then
		c.bindCap = math.max(nBinds, 32)
		c.vars = CompilerFolding.createVariables(c.bindCap)
		for _, k in CTX_BIND_ARR do
			c[k] = table.create(c.bindCap)
		end
	end
	for _, k in CTX_ZEROS do
		c[k] = 0
	end
	for _, k in CTX_FALSES do
		c[k] = false
	end
	c.bytecode, c.arena, c.arenaSymbolMap, c.origNodeCount, c.origBindingCount, c.origSymbolCount =
		bytecode, arena, arenaSymMap, #arena.nodes, origBind, #symbols
	c.nodes, c.kinds, c.starts, c.finishes, c.listFirsts, c.listCounts, c.listValues =
		arena.nodes, arena.kinds, arena.starts, arena.finishes, arena.listFirsts, arena.listCounts, arena.listValues
	c.bindings, c.symbols, c.symbolByName, c.lineStarts = bindings, symbols, symMap, lineStarts
	c.lastLineIdx, c.lastLineStart, c.lastLineEnd, c.lastLineNum = 1, lineStarts[1] or 0, lineStarts[2] or math.huge, 1
	c.opts, c.optimizationLevel, c.debugLevel, c.typeInfoLevel = opts, optL, dbgL, tiL
	c.recordDebug, c.coverageLevel, c.vectorPrecision, c.flags = dbgL >= 2 or tiL >= 1, covL, vecP, fl
	c.flagExportValue, c.flagExpIfLocal = useEx, fl.LuauExperimentalIfLocalSyntax == true
	c.flagExpWhileLocal, c.flagDebugClasses =
		fl.LuauExperimentalWhileLocalSyntax == true, fl.DebugLuauUserDefinedClasses == true
	c.needsRemarks, c.mainFlags, c.rootId, c.allowDirectives =
		bytecode:needsDebugRemarks(), mainFlags, pr.root, allowDir
	c.exportTableLocalId, c.curBlockMinFinish = expLid, math.huge
	c.builtinsFold, c.builtinsFoldLibraryK, c.currentFunctionNode, c.currClasses = nil, nil, nil, nil
	c.exports = if allocEx then mkExports() else EMPTY_EXPORTS
	c.scratchTableShape.length, c.scratchTableShape.hasConstants = 0, false
	if useEx then
		local expSym: number = symMap["__EXP"] or (#symbols + 1)
		if symbols[expSym] == nil then
			symbols[expSym], symMap["__EXP"] = "__EXP", expSym
		end
		local lastId = #bindings
		local lb = if lastId > 0 then bindings[lastId] else nil
		if lb and lb.name == expSym and lb.start == 0 and lb.finish == 0 then
			c.exportTableLocalId = lastId
		else
			local eb: any = { name = expSym, start = 0, finish = 0, annotation = 0, shadow = 0, functionDepth = 0 }
			eb.loopDepth, eb.scopeDepth, eb.isConst, eb.isExported = 0, 1, true, false
			bindings[expLid] = eb
		end
	end
	return c
end
local function releaseCompilerCtx(ctx: Ctx, prevActiveCtx: Ctx?)
	setActiveCtx(prevActiveCtx)
	if ctx ~= sharedCompilerCtx then
		return
	end
	ctx.currentFunctionId, ctx.currentFunctionNode, ctx.exports, ctx.currClasses = 0, nil, EMPTY_EXPORTS, nil
	ctx.builtinsFold, ctx.builtinsFoldLibraryK, ctx.arenaSymbolMap = nil, nil, nil
	for _, st in { ctx.exprChanges, ctx.localChanges } do
		st.top = 0
		if #st.keys > 0 then
			table.clear(st.keys)
			table.clear(st.prevTypes)
			table.clear(st.prevVals)
			if st.prevConsts then
				table.clear(st.prevConsts)
			end
		end
	end
	local dropN, dropB = ctx.nodeCap > 65536, ctx.bindCap > 16384
	ctx.nodeCap, ctx.bindCap = if dropN then 0 else ctx.nodeCap, if dropB then 0 else ctx.bindCap
	if not dropB then
		CompilerFolding.clearVariables(ctx.vars)
	end
	local function resetArrs(keys: { string }, drop: boolean)
		for _, k in keys do
			if drop then
				ctx[k] = nil
			else
				table.clear(ctx[k])
			end
		end
	end
	resetArrs(CTX_NODE_ARR, dropN)
	resetArrs(CTX_BIND_ARR, dropB)
	for _, k in CTX_TABLES do
		if next(ctx[k]) ~= nil then
			table.clear(ctx[k])
		end
	end
	for _, k in CTX_REFS do
		ctx[k] = DUMMY_EMPTY
	end
	compilerCtxBusy = false
end
local function runCompilePipeline(ctx: Ctx, bytecode: any)
	setActiveCtx(ctx)
	local rootNode, doO1 = cNodes[ctx.rootId], ctx.optimizationLevel >= 1
	local function runTrack(enableO1: boolean): ({ number }, boolean)
		CompilerFolding.assignMutable(ctx.globals, ctx.symbolByName, ctx.opts.mutableGlobals)
		return CompilerFolding.trackValuesAndAnalyzeO1(ctx, enableO1)
	end
	local funcNodeIds, hasNative = runTrack(doO1)
	if hasNative and ctx.allowDirectives then
		ctx.optimizationLevel, ctx.typeInfoLevel, ctx.recordDebug = 2, 1, true
		if not doO1 then
			table.clear(ctx.globals)
			CompilerFolding.clearVariables(ctx.vars)
			if ctx.flags.LuauOptimizeExportTable then
				table.clear(ctx.exports.exportedFunctions)
				table.clear(ctx.exports.exportedVariables)
			end
			funcNodeIds = runTrack(true)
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
	if ctx.debugLevel == 0 and bytecode.dumpFlags == 0 then
		bytecode:setNoDebugLines(true)
	end
	if ctx.optimizationLevel >= 1 then
		CompilerFolding.foldConstants(ctx, ctx.rootId, nil, nil, ctx.funcReadTableLocal)
	end
	if ctx.opts.userdataTypes then
		if #ctx.opts.userdataTypes > (Types.LBC_TYPE_TAGGED_USERDATA_END - Types.LBC_TYPE_TAGGED_USERDATA_BASE) then
			local msg = "Exceeded userdata type limit in the compilation options"
			raiseCompileError(ctx, rootNode.start, rootNode.finish, msg)
		end
		for _, udName in ctx.opts.userdataTypes do
			ctx.userdataTypes[udName] = bytecode:addUserdataType(udName)
		end
	end
	if ctx.typeInfoLevel >= 1 or ctx.optimizationLevel >= 2 then
		getCompilerTypes().buildTypeMap(ctx, kl)
	end
	if ctx.flagDebugClasses and (ctx.arena.hasClasses or ctx.hasClasses) then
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
	local mainNode = table.clone(MAIN_NODE_TMPL)
	mainNode.start, mainNode.finish, mainNode.body = rootNode.start, rootNode.finish, ctx.rootId
	bytecode:setMainFunction(compileFunction(ctx, #cNodes + 1, ctx.mainFlags, mainNode))
	bytecode:finalize()
end
local function parseErrObj(line: number, s: number, f: number, msg: string): any
	return { status = "parseError", line = line, start = s, finish = f, message = msg }
end
local function checkParseResultError(pr: any): any?
	if type(pr) ~= "table" or type(pr.arena) ~= "table" or type(pr.arena.nodes) ~= "table" then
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
	if not rn or rn.kind ~= K_Blk then
		local s, f = if rn then rn.start or 0 else 0, if rn then rn.finish or 0 else 0
		return parseErrObj(1, s, f, "Compile requires a chunk ParseResult with an AstStatBlock root")
	end
	return nil
end
local RESULT_BCB_OPTS = table.freeze({ serializeBytes = true, retainProto = false })
local RESULT_ENC_OPTS = table.freeze({ serializeBytes = true, retainProto = true })
local PROTO_BCB_OPTS = table.freeze({ serializeBytes = false, retainProto = true })
local pooledBcb: BytecodeBuilder.BytecodeBuilderImpl?, bcbBusy = nil, false
local function validateInput(src: any, opts: CompileOptions?)
	local st = type(src)
	if st ~= "string" and not (st == "table" and type(src.arena) == "table" and type(src.root) == "number") then
		CallerError.throw("Expected source string or ParseResult table, got " .. st, 2)
	end
	validateCompileOptions(opts)
end
local function compileWith(
	srcOrPr: any,
	opts: CompileOptions?,
	bcbOpts: any?,
	skipVal: boolean?,
	poolB: boolean?
): (boolean, any, any, PublicTypes.ParseResult, boolean)
	if not skipVal then
		validateInput(srcOrPr, opts)
	end
	if type(srcOrPr) == "string" and ParserMod == nil then
		ParserMod = require("./Parser")
	end
	local pr: PublicTypes.ParseResult = if type(srcOrPr) == "string"
		then ParserMod.parse(srcOrPr, if opts then opts.parseOptions else nil)
		else srcOrPr
	local parseErr = checkParseResultError(pr)
	if parseErr ~= nil then
		return false, nil, parseErr, pr, false
	end
	local enc, effOpts: any = if opts and bcbOpts ~= PROTO_BCB_OPTS then opts.encoder else nil, bcbOpts
	if opts ~= nil and opts.maxInstructions ~= nil then
		local sb, rp = if bcbOpts then bcbOpts.serializeBytes else true, if bcbOpts then bcbOpts.retainProto else false
		effOpts = { serializeBytes = sb, retainProto = rp, maxInstructions = opts.maxInstructions }
	end
	local isPooled, bcb: BytecodeBuilder.BytecodeBuilderImpl = false, nil :: any
	if poolB and not bcbBusy then
		bcbBusy, isPooled = true, true
		if pooledBcb ~= nil then
			pooledBcb:reset(enc, effOpts)
		else
			pooledBcb = BytecodeBuilder.new(enc, nil, effOpts)
		end
		bcb = pooledBcb :: BytecodeBuilder.BytecodeBuilderImpl
	else
		bcb = BytecodeBuilder.new(enc, nil, effOpts)
	end
	local customFlags, origF, customKeys = if opts then opts.flags else nil, bcb.flags, (bcb :: any).customFlagKeys
	local hasBOver = customKeys ~= nil or (origF ~= CompilerFlags and origF ~= BytecodeDefs.CompilerFlags)
	if defUpstreamF == nil then
		upstreamPF, studioPF = Profiles.resolve("upstream"), Profiles.resolve("studio")
		local o1, o2 = table.clone(CompilerFlags :: { [string]: any }), table.clone(CompilerFlags :: { [string]: any })
		copyInto(o1, upstreamPF)
		copyInto(o2, studioPF)
		defUpstreamF, defStudioF = table.freeze(o1), table.freeze(o2)
	end
	if not hasBOver and customFlags == nil and (pr.flags == upstreamPF or pr.flags == studioPF) then
		bcb.flags = if pr.flags == upstreamPF then defUpstreamF else defStudioF
	else
		local bf = table.clone(CompilerFlags :: { [string]: any })
		copyInto(bf, pr.flags)
		if customKeys ~= nil then
			for k in customKeys do
				bf[k] = origF[k]
			end
		elseif hasBOver then
			for k, v in origF :: { [string]: any } do
				bf[k] = if v ~= (BytecodeDefs.CompilerFlags :: { [string]: any })[k] then v else bf[k]
			end
		end
		copyInto(bf, customFlags)
		bcb.flags = bf
	end
	if (bcbOpts == RESULT_BCB_OPTS or bcbOpts == RESULT_ENC_OPTS) and opts and opts.dumpFlags then
		bcb:setDumpFlags(opts.dumpFlags)
		local df = BytecodeBuilder.DumpFlags
		if bit32.btest(opts.dumpFlags, bit32.bor(df.Source, df.Remarks)) then
			bcb:setDumpSource(pr.source)
		end
	end
	local prevActiveCtx, ctx = activeCtx, createCompilerCtx(bcb, pr, opts)
	local ok, err = (pcall :: any)(runCompilePipeline, ctx, bcb)
	releaseCompilerCtx(ctx, prevActiveCtx)
	if not ok then
		bcbBusy = if isPooled then false else bcbBusy
		if type(err) == "table" and (err :: any).compileError then
			return false, nil, err, pr, false
		end
		error(err, 0)
	end
	return true, bcb, nil, pr, isPooled
end
local function compile(source: string | PublicTypes.ParseResult, options: CompileOptions?): (string?, string?)
	local ok, bcb, errObj, _, isPooled = compileWith(source, options, nil, nil, true)
	if not ok then
		return nil, string.format(":%d: %s", errObj.line, errObj.message)
	end
	local bc = bcb:getBytecode()
	bcbBusy = if isPooled then false else bcbBusy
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
	options: CompileOptions?
): (PublicTypes.ProtoModule?, string?)
	validateInput(source, options)
	if options ~= nil and options.encoder ~= nil then
		CallerError.throw(
			"Invalid CompileOptions.encoder: compileProto returns canonical ProtoModule IR; use compile() for encoded binary bytecode",
			2
		)
	end
	local ok, bcb, errObj, _, isPooled = compileWith(source, options, PROTO_BCB_OPTS, true, true)
	if not ok then
		return nil, string.format(":%d: %s", errObj.line, errObj.message)
	end
	local okMod, modOrErr = pcall(bcb.toProtoModule, bcb)
	bcbBusy = if isPooled then false else bcbBusy
	if not okMod then
		error(modOrErr, 0)
	end
	return modOrErr, nil
end

return table.freeze({
	--[[
	Default Luau 0.749 compiler flags, overridable per call through `CompileOptions.flags`.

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
