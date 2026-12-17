--!strict
--!optimize 2
--!native
-- Luau 0.750 function inlining and constant numeric loop unrolling (CompileSyntax flat-vector edition).
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local BytecodeDefs = require("./BytecodeDefs")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerExpr = require("./CompilerExpr")
local CompilerFolding = require("./CompilerFolding")
local CompilerTypes = require("./CompilerTypes")

local OP, Builtins = BytecodeDefs.Opcodes, BytecodeDefs.Builtins
local CT, TERM_K = CompilerBuiltins.ConstantType, CompilerFolding.TERM_K

const ExprLocal = 6
const ExprGlobal = 7
const ExprVarargs = 8
const ExprCall = 9
const ExprMethodCall = 10
const ExprTableCall = 11
const ExprIndexName = 12
const ExprFunction = 14
const ExprBinaryOr = 38
const StatClass = 63
const StatError = 79

const kInvalidReg = 255
const kDefaultAllocPc = 0xffffffff
local EMPTY_JUMP_LIST: { number } = table.freeze({}) :: { number }
local SINGLE_TRUE_VARC: { boolean } = table.freeze({ true })
local compileExpr, compileExprCall = CompilerExpr.compileExpr, CompilerExpr.compileExprCall
local compileExprVarargs, compileExprAutoTemp = CompilerExpr.compileExprVarargs, CompilerExpr.compileExprAutoTemp
local compileExprSide, isExprMultRet = CompilerExpr.compileExprSide, CompilerExpr.isExprMultRet
local getFunctionExpr = CompilerExpr.getFunctionExpr
type Ctx = CompilerExpr.CompilerCtx
type AstLocalVisitor = (Ctx, number, vector, any, any) -> boolean
local D: any = nil
local allocReg: any, isConstant: any, pushLocal: any, popLocals: any, closeLocals: any
local compileStat: any, popStatLocals: any, patchJumps: any, popPool: any, pushPool: any

local function bind(deps: any)
	D = deps
	allocReg, isConstant, pushLocal, popLocals = deps.allocReg, deps.isConstant, deps.pushLocal, deps.popLocals
	closeLocals, compileStat, popStatLocals = deps.closeLocals, deps.compileStat, deps.popStatLocals
	patchJumps, popPool, pushPool = deps.patchJumps, deps.popPool, deps.pushPool
end

local function remark(ctx: Ctx, fmt: string, ...: any)
	if ctx.needsRemarks then
		ctx.bytecode:addDebugRemark(if select("#", ...) > 0 then string.format(fmt, ...) else fmt)
	end
end

local function undoFold(ctx: Ctx, argsList: number, clearInit: boolean, eTop: number, lTop: number)
	local lists, lt, lvals, vo, vi = ctx.lists, ctx.locstantTypes, ctx.locstantVals, ctx.vars.owner, ctx.vars.init
	local count = lists[argsList]
	for i = argsList + 1, argsList + count do
		local id = lists[i]
		if lt[id] ~= nil then
			lt[id], lvals[id] = CT.Unknown, nil
		end
		if clearInit and vo[id] ~= nil then
			vi[id] = 0
		end
	end
	if clearInit then
		table.clear(ctx.shareClosureCache)
	end
	if ctx.exprChanges.top > eTop then
		CompilerFolding.undoChanges(ctx.constTypes, ctx.constVals, ctx.exprChanges, eTop)
	end
	if ctx.localChanges.top > lTop then
		CompilerFolding.undoChanges(lt, lvals, ctx.localChanges, lTop, ctx.vars)
	end
end

local function visitAstLocalNode(
	ctx: Ctx,
	id0: number,
	onLoc: AstLocalVisitor,
	a1: any,
	a2: any,
	skipFns: boolean?,
	onFn: AstLocalVisitor?
): boolean
	local nodes = ctx.nodes
	return CompilerBuiltins.walkAst(ctx.tree, id0, function(id, k)
		if k == ExprLocal then
			return onLoc(ctx, id, nodes[id], a1, a2)
		elseif k == ExprFunction then
			return if onFn then onFn(ctx, id, nodes[id], a1, a2) elseif skipFns then false else nil
		elseif k == StatClass or k == StatError then
			return false
		end
		return nil
	end)
end

local function canDeferUndo(ctx: Ctx, eid: number, fid: number): boolean
	local eLoc, fLoc = ctx.locs[eid], ctx.locs[fid]
	if eLoc.y >= fLoc.x and eLoc.x <= fLoc.y then
		return false
	end
	local argsList = ctx.nodes[eid].z
	local lists = ctx.lists
	local c = lists[argsList]
	if c == 0 then
		return true
	end
	local nodes = ctx.nodes
	for i = argsList + 1, argsList + c do
		local aid = lists[i]
		local ak = nodes[aid].x
		if not isConstant(ctx, aid) and ak ~= ExprLocal and ak ~= ExprGlobal then
			return false
		end
	end
	return true
end

local function costModelCall(
	ctx: Ctx,
	eid: number,
	fid: number,
	fi: any,
	keep: boolean
): (number, number, boolean, number, number)
	local nodes, lists = ctx.nodes, ctx.lists
	local fnData = nodes[fid]
	local fnRec = ctx.funcRecs[fnData.z]
	local fArgs, cArgs = fnRec.args, nodes[eid].z
	local fac, cac = lists[fArgs], lists[cArgs]
	local vw, lt, lvals = ctx.vars.written, ctx.locstantTypes, ctx.locstantVals
	local ct, cv, hasC = ctx.constTypes, ctx.constVals, false
	for i = 1, fac do
		local vid = lists[fArgs + i]
		local aid = if i <= cac then lists[cArgs + i] else 0
		if i == cac and fac > cac and isExprMultRet(ctx, aid) then
			break
		elseif not vw[vid] then
			if aid == 0 then
				lt[vid], lvals[vid], hasC = CT.Nil, false, true
			elseif isConstant(ctx, aid) then
				lt[vid], lvals[vid], hasC = ct[aid], cv[aid], true
			end
		end
	end
	local noUpv = #fi.upvals == 0 or (#ctx.inlineFrames == 0 and ctx.trialDepth == 0)
	if not hasC and not ctx.funcReadTableLocal[fid] and noUpv and ctx.inlineBuiltinTop == 0 then
		return fi.costLo, fi.costHi, false, 0, 0
	end
	local oldET, oldLT = ctx.exprChanges.top, ctx.localChanges.top
	CompilerFolding.foldConstants(ctx, fnData.y, ctx.exprChanges, ctx.localChanges, nil)
	local lo, hi = CompilerTypes.modelCost(ctx, fnData.y, fArgs, 0, nil)
	if keep then
		return lo, hi, true, oldET, oldLT
	end
	undoFold(ctx, fArgs, false, oldET, oldLT)
	return lo, hi, false, 0, 0
end

local function isLocalRegEq(ctx: Ctx, _id: number, d: vector, reg: number): boolean
	return D.getLocalReg(ctx, d.y) == reg
end

local function isRegUsedInArgs(ctx: Ctx, eid: number, curId: number, curIdx: number, reg: number): boolean
	local lists = ctx.lists
	local cArgs = ctx.nodes[eid].z
	local cac = lists[cArgs]
	for j = curIdx + 1, cac do
		if visitAstLocalNode(ctx, lists[cArgs + j], isLocalRegEq, reg, nil, false) then
			return true
		end
	end
	if curId ~= 0 then
		local ck = ctx.nodes[curId].x
		if
			(ck == ExprCall or ck == ExprMethodCall or ck == ExprTableCall)
			and visitAstLocalNode(ctx, curId, isLocalRegEq, reg, nil, false)
		then
			return true
		end
	end
	return false
end

local function pushArg(ctx: Ctx, lid: number, reg: number, ct: number, cv: any, apc: number, initId: number)
	local t = ctx.inlineArgTop + 1
	ctx.inlineArgTop, ctx.inlineArgLocalIds[t], ctx.inlineArgRegs[t] = t, lid, reg
	ctx.inlineArgTypes[t], ctx.inlineArgVals[t], ctx.inlineArgAllocPcs[t], ctx.inlineArgInits[t] = ct, cv, apc, initId
end

local function prepArgs(
	ctx: Ctx,
	eid: number,
	fArgs: number,
	cArgs: number,
	tgt: number,
	fi: any,
	noElide: boolean
): (number, number)
	local argStart, lists, vw = ctx.inlineArgTop, ctx.lists, ctx.vars.written
	local fac, cac = lists[fArgs], lists[cArgs]
	local retIsP, retLoc = fi.returnKind == 2 and not noElide, fi.returnLocal
	local nodes = ctx.nodes
	for i = 1, fac do
		local vid = lists[fArgs + i]
		local aid = if i <= cac then lists[cArgs + i] else 0
		local canT = retIsP and retLoc == vid
		if i == cac and fac > cac and isExprMultRet(ctx, aid) then
			local tail, ak = (fac - cac) + 1, nodes[aid].x
			local temp, apc = allocReg(ctx, aid, tail), ctx.bytecode.insnCount
			if ak == ExprCall or ak == ExprMethodCall or ak == ExprTableCall then
				compileExprCall(ctx, aid, temp, tail, true)
			elseif ak == ExprVarargs then
				compileExprVarargs(ctx, aid, temp, tail)
			else
				error("Unexpected expression type")
			end
			for j = i, fac do
				pushArg(ctx, lists[fArgs + j], temp + (j - i), CT.Unknown, nil, apc, 0)
			end
			break
		elseif vw[vid] then
			local useT = canT and not isRegUsedInArgs(ctx, eid, aid, i, tgt)
			local temp = if useT then tgt else allocReg(ctx, if aid ~= 0 then aid else eid, 1)
			local apc = if useT then kDefaultAllocPc else ctx.bytecode.insnCount
			if aid ~= 0 then
				compileExpr(ctx, aid, temp, true)
			else
				ctx.bytecode:emitABC(OP.LOP_LOADNIL, temp, 0, 0)
			end
			pushArg(ctx, vid, temp, CT.Unknown, nil, apc, 0)
		elseif aid == 0 then
			pushArg(ctx, vid, kInvalidReg, CT.Nil, false, kDefaultAllocPc, 0)
		elseif isConstant(ctx, aid) then
			pushArg(ctx, vid, kInvalidReg, ctx.constTypes[aid], ctx.constVals[aid], kDefaultAllocPc, 0)
		else
			local leId = D.getExprLocal(ctx, aid)
			local reLid = if leId ~= 0 then nodes[leId].y else 0
			local reg = if leId ~= 0 then D.getExprLocalReg(ctx, leId) else -1
			if reg >= 0 and (reLid == 0 or not vw[reLid]) then
				local init = if reLid ~= 0 and ctx.vars.owner[reLid] ~= nil then ctx.vars.init[reLid] else 0
				pushArg(ctx, vid, reg, CT.Unknown, nil, kDefaultAllocPc, init)
			elseif canT and not isRegUsedInArgs(ctx, eid, aid, i, tgt) then
				compileExpr(ctx, aid, tgt, true)
				pushArg(ctx, vid, tgt, CT.Unknown, nil, kDefaultAllocPc, 0)
			else
				local temp, apc = allocReg(ctx, aid, 1), ctx.bytecode.insnCount
				pushArg(ctx, vid, compileExprAutoTemp(ctx, aid, temp, tgt), CT.Unknown, nil, apc, aid)
			end
		end
	end
	for i = fac + 1, cac do
		compileExprSide(ctx, lists[cArgs + i])
	end
	return argStart, ctx.inlineArgTop
end

local function canResolveBiInit(ctx: Ctx, cur: number, vis: { [number]: boolean }): boolean
	local nodes, vw, vi = ctx.nodes, ctx.vars.written, ctx.vars.init
	while cur ~= 0 and not vis[cur] do
		vis[cur] = true
		local d = nodes[cur]
		local k = d.x
		if k == ExprLocal then
			local lid = d.y
			local ni = if not vw[lid] then vi[lid] else nil
			if ni and ni ~= 0 then
				cur = ni
				continue
			end
		elseif k == ExprGlobal then
			return true
		elseif k == ExprIndexName then
			cur = d.y
			continue
		elseif k == ExprBinaryOr then
			return canResolveBiInit(ctx, d.y, vis) or canResolveBiInit(ctx, d.z, vis)
		end
		return false
	end
	return false
end

local function compileInlinedCall(
	ctx: Ctx,
	eid: number,
	fid: number,
	tgt: number,
	tc: number,
	mr: boolean,
	folded: boolean,
	fET: number,
	fLT: number
)
	local oldTop, oldLocals, bc, fl = ctx.regTop, #ctx.localStack, ctx.bytecode, ctx.flags
	assert(not mr, "inlined call cannot be multRet")
	local nodes, lists = ctx.nodes, ctx.lists
	local fnData = nodes[fid]
	local fnBody, fnRec = fnData.y, ctx.funcRecs[fnData.z]
	local fArgs, cArgs = fnRec.args, nodes[eid].z
	local fi = assert(ctx.functions[fid], "missing function info")
	local origTgt = tgt
	for i = 0, tc - 1 do
		if ctx.regCaptured[tgt + i] then
			tgt = allocReg(ctx, eid, tc)
			break
		end
	end
	local noElide = fi.returnLocalCaptured or tc == 0 or ctx.regCaptured[tgt]
	local argS, argE = prepArgs(ctx, eid, fArgs, cArgs, tgt, fi, noElide)
	local chkBi, hasBiArg, hasC, addedInit = ctx.funcHasCalls[fid] == true, false, false, false
	local vo, vi, lt, lvals = ctx.vars.owner, ctx.vars.init, ctx.locstantTypes, ctx.locstantVals
	for idx = argS + 1, argE do
		local ctype, lid = ctx.inlineArgTypes[idx], ctx.inlineArgLocalIds[idx]
		if ctype == CT.Unknown then
			pushLocal(ctx, lid, ctx.inlineArgRegs[idx], ctx.inlineArgAllocPcs[idx])
			local ai = ctx.inlineArgInits[idx]
			if ai ~= 0 then
				if vo[lid] ~= nil then
					vi[lid], addedInit = ai, true
				end
				if chkBi and not hasBiArg then
					table.clear(ctx.builtinInitVisited)
					hasBiArg = canResolveBiInit(ctx, ai, ctx.builtinInitVisited)
				end
			end
		else
			lt[lid], lvals[lid], hasC = ctype, ctx.inlineArgVals[idx], true
		end
	end
	ctx.inlineArgTop = argS
	if addedInit then
		table.clear(ctx.shareClosureCache)
	end
	local oldBiTop, addedBi = ctx.inlineBuiltinTop, false
	if hasBiArg then
		table.clear(ctx.inlineBuiltins)
		CompilerBuiltins.analyzeBuiltins(ctx.inlineBuiltins, ctx.globals, ctx.vars, ctx.opts, fnBody, ctx.tree, fl)
		if next(ctx.inlineBuiltins) ~= nil then
			local bMap, keys, ov, bTop = ctx.builtins, ctx.inlineBuiltinKeys, ctx.inlineBuiltinOldVals, oldBiTop
			for cid, bfid in ctx.inlineBuiltins do
				local oldB = bMap[cid] or Builtins.LBF_NONE
				if bfid ~= oldB then
					bTop += 1
					keys[bTop], ov[bTop], bMap[cid], addedBi = cid, oldB, bfid, true
				end
			end
			ctx.inlineBuiltinTop = bTop
			table.clear(ctx.inlineBuiltins)
		end
	end
	local fPool, frames = ctx.inlineFramePool, ctx.inlineFrames
	local frame: any = table.remove(fPool) or {}
	frame.func, frame.oldLocals, frame.target, frame.targetCount = fid, oldLocals, tgt, tc
	frame.resultLocal = if fi.returnKind == 3 and not noElide then fi.returnLocal else 0
	frame.returnJumps, frame.oldBuiltinTop = popPool(ctx.jumpListPool), oldBiTop
	frame.oldExprChangeTop = if folded then fET else ctx.exprChanges.top
	frame.oldLocalChangeTop = if folded then fLT else ctx.localChanges.top
	frames[#frames + 1] = frame
	local upvInl = #fi.upvals > 0 and (#frames > 1 or ctx.trialDepth > 0)
	local needFold = if folded
		then (addedBi or addedInit)
		else (hasC or addedBi or ctx.funcReadTableLocal[fid] or upvInl)
	if needFold then
		CompilerFolding.foldConstants(ctx, fnBody, ctx.exprChanges, ctx.localChanges, nil)
	end
	local term, callerCls = false, ctx.currClasses
	ctx.currClasses = if ctx.flagDebugClasses and ctx.enclosingClasses[fid]
		then ctx.enclosingClasses[fid]
		else callerCls
	local bodyList = nodes[fnBody].y
	local bcCount = lists[bodyList]
	local po, pb, plc, pmf = D.enterBlockLive(ctx, fnBody)
	for i = bodyList + 1, bodyList + bcCount do
		local sid = lists[i]
		popStatLocals(ctx, sid)
		compileStat(ctx, sid)
		if TERM_K[nodes[sid].x] and CompilerFolding.alwaysTerminates(ctx.tree, ctx.constTypes, ctx.constVals, sid) then
			term = true
			local rj = frame.returnJumps
			if #rj > 0 and rj[#rj] == bc:emitLabel() - 1 then
				bc:undoEmit(OP.LOP_JUMP)
				rj[#rj] = nil
			end
			break
		end
	end
	D.leaveBlockLive(ctx, po, pb, plc, pmf)
	ctx.currClasses = callerCls
	if not term then
		closeLocals(ctx, oldLocals)
		for i = 0, tc - 1 do
			bc:emitABC(OP.LOP_LOADNIL, tgt + i, 0, 0)
		end
	end
	popLocals(ctx, oldLocals)
	patchJumps(ctx, eid, frame.returnJumps, bc:emitLabel())
	frames[#frames] = nil
	pushPool(ctx.jumpListPool, frame.returnJumps)
	frame.returnJumps = EMPTY_JUMP_LIST
	fPool[#fPool + 1] = frame
	if ctx.inlineBuiltinTop > frame.oldBuiltinTop then
		local bMap, keys, ov = ctx.builtins, ctx.inlineBuiltinKeys, ctx.inlineBuiltinOldVals
		for i = ctx.inlineBuiltinTop, frame.oldBuiltinTop + 1, -1 do
			bMap[keys[i]] = ov[i]
		end
		ctx.inlineBuiltinTop = frame.oldBuiltinTop
	end
	undoFold(ctx, fArgs, true, frame.oldExprChangeTop, frame.oldLocalChangeTop)
	if tgt ~= origTgt then
		for i = 0, tc - 1 do
			bc:emitABC(OP.LOP_MOVE, origTgt + i, tgt + i, 0)
		end
	end
	ctx.regTop = oldTop
end

local function tryInline(ctx: Ctx, eid: number, fid: number, tgt: number, tc: number, mr: boolean): boolean
	local fi, fl = assert(ctx.functions[fid], "missing function info"), ctx.flags
	local tBase, tBoost, dLim =
		fl.LuauCompileInlineThreshold, fl.LuauCompileInlineThresholdMaxBoost, fl.LuauCompileInlineDepth
	if ctx.regTop > 128 or fi.stackSize > 32 then
		remark(ctx, "inlining failed: high register pressure")
		return false
	elseif #ctx.inlineFrames >= dLim then
		remark(ctx, "inlining failed: too many inlined frames")
		return false
	elseif mr then
		remark(ctx, "inlining failed: can't convert fixed returns to multret")
		return false
	end
	for i = 1, #ctx.inlineFrames do
		if ctx.inlineFrames[i].func == fid then
			remark(ctx, "inlining failed: can't inline recursive calls")
			return false
		end
	end
	if ctx.flagDebugClasses and ctx.enclosingClasses[fid] then
		local cc, caller = ctx.enclosingClasses[fid], ctx.currClasses
		local mis = caller == nil or #cc > #caller
		if not mis and caller ~= nil then
			for i = 1, #cc do
				if cc[i] ~= caller[i] then
					mis = true
					break
				end
			end
		end
		if mis then
			remark(ctx, "inlining failed: mismatched enclosing classes")
			return false
		end
	end
	local nodes, lists = ctx.nodes, ctx.lists
	local exprData, fnRec = nodes[eid], ctx.funcRecs[nodes[fid].z]
	local fArgs, cArgs = fnRec.args, exprData.z
	local fac, cac = lists[fArgs], lists[cArgs]
	local varc, hasC, maxArgs = ctx.inlineVarc, false, math.min(fac, 8)
	for i = 1, math.min(maxArgs, cac) do
		if isConstant(ctx, lists[cArgs + i]) then
			if not hasC then
				for j = 1, 8 do
					varc[j] = false
				end
				hasC = true
			end
			varc[i] = true
		end
	end
	if cac < maxArgs and (cac == 0 or not isExprMultRet(ctx, lists[cArgs + cac])) then
		if not hasC then
			for j = 1, 8 do
				varc[j] = false
			end
			hasC = true
		end
		for i = cac + 1, maxArgs do
			varc[i] = true
		end
	end
	local inlCost, folded, fET, fLT = 0, false, 0, 0
	if hasC then
		local lo, hi
		lo, hi, folded, fET, fLT = costModelCall(ctx, eid, fid, fi, canDeferUndo(ctx, eid, fid))
		inlCost = CompilerTypes.computeCost(lo, hi, varc, maxArgs)
	else
		inlCost = CompilerTypes.computeCost(fi.costLo, fi.costHi, nil, 0)
	end
	local baseCost = CompilerTypes.computeCost(fi.costLo, fi.costHi, nil, 0) + 3
	local profit = if inlCost == 0 then tBoost else math.min(tBoost, math.floor(100 * baseCost / inlCost))
	local isIife = CompilerFolding.unwrapExprOfType(ctx.tree, exprData.y, ExprFunction) ~= 0
	local maxLeft = ctx.bytecode.maxInstructions - ctx.bytecode:getTotalInsnCount()
	if (inlCost > math.floor(tBase * profit / 100) and not isIife) or inlCost > maxLeft then
		if folded then
			undoFold(ctx, fArgs, false, fET, fLT)
		end
		remark(ctx, "inlining failed: too expensive (cost %d, profit %.2fx)", inlCost, profit / 100)
		return false
	end
	remark(ctx, "inlining succeeded (cost %d, profit %.2fx, depth %d)", inlCost, profit / 100, #ctx.inlineFrames)
	compileInlinedCall(ctx, eid, fid, tgt, tc, mr, folded, fET, fLT)
	return true
end

local function tryInlineCallExpr(
	ctx: Ctx,
	eid: number,
	exprData: vector,
	tgt: number,
	tc: number,
	isMR: boolean
): boolean
	if ctx.optimizationLevel >= 2 and exprData.x ~= ExprMethodCall then
		local fid = getFunctionExpr(ctx, exprData.y)
		local fi = if fid ~= 0 then ctx.functions[fid] else nil
		if fi and fi.canInline then
			return tryInline(ctx, eid, fid, tgt, tc, isMR)
		elseif fid ~= 0 and ctx.needsRemarks then
			local fnRec = ctx.funcRecs[ctx.nodes[fid].z]
			local why = if fnRec.vararg
				then "function is variadic"
				elseif not fi then "can't inline recursive calls"
				elseif ctx.getfenvUsed or ctx.setfenvUsed then "module uses getfenv/setfenv"
				else nil
			if why then
				remark(ctx, "inlining failed: " .. why)
			end
		end
	end
	return false
end

local function tryCompileUnrolledFor(ctx: Ctx, statId: number, tBase: number, tBoost: number): boolean
	local nodes, ct, cv, bc = ctx.nodes, ctx.constTypes, ctx.constVals, ctx.bytecode
	local d1, d2 = nodes[statId], nodes[statId + 1]
	local varId, fromId, toId, stepId, bodyId = d1.y, d1.z, d2.x, d2.y, d2.z
	if ct[fromId] ~= CT.Number or ct[toId] ~= CT.Number or (stepId ~= 0 and ct[stepId] ~= CT.Number) then
		remark(ctx, "loop unroll failed: invalid iteration count")
		return false
	end
	local fromN, toN = cv[fromId] :: number, cv[toId] :: number
	local stepN = if stepId ~= 0 then cv[stepId] :: number else 1.0
	local trips = CompilerTypes.getTripCount(fromN, toN, stepN)
	if trips < 0 then
		remark(ctx, "loop unroll failed: invalid iteration count")
		return false
	elseif trips == 0 then
		remark(ctx, "loop unroll succeeded: empty loop")
		return true
	elseif trips > tBase then
		remark(ctx, "loop unroll failed: too many iterations (%d)", trips)
		return false
	elseif ctx.vars.written[varId] then
		remark(ctx, "loop unroll failed: mutable loop variable")
		return false
	end
	local tc = if #ctx.inlineFrames == 0 and ctx.trialDepth == 0 then ctx.alwaysTermCache else nil
	local cLo, cHi = CompilerTypes.modelCost(ctx, bodyId, 1, varId, tc)
	local uCost = CompilerTypes.computeCost(cLo, cHi, SINGLE_TRUE_VARC, 1) * trips
	local bCost = (CompilerTypes.computeCost(cLo, cHi, nil, 0) + 1) * trips
	local profit = if uCost == 0 then tBoost else math.min(tBoost, math.floor(100 * bCost / uCost))
	if uCost > math.floor(tBase * profit / 100) then
		local fmt = "loop unroll failed: too expensive (iterations %d, cost %d, profit %.2fx)"
		remark(ctx, fmt, trips, uCost, profit / 100)
		return false
	end
	remark(ctx, "loop unroll succeeded (iterations %d, cost %d, profit %.2fx)", trips, uCost, profit / 100)
	local ol, oj, ld = #ctx.localStack, ctx.loopJumpCount, ctx.loopDepth + 1
	ctx.loopDepth, ctx.loopLocalOffsets[ld], ctx.loopLocalOffsetsContinue[ld], ctx.loopContinueUsed[ld] = ld, ol, ol, 0
	local recFix = ctx.flags.LuauCompileConstantRecordFix == true
	local oldET, oldLT = if recFix then ctx.exprChanges.top else 0, if recFix then ctx.localChanges.top else 0
	if not recFix then
		ctx.exprChanges.top, ctx.localChanges.top = 0, 0
	end
	for i = 1, #ctx.inlineFrames do
		ctx.funcReadTableLocal[ctx.inlineFrames[i].func] = true
	end
	ctx.trialDepth += 1
	local ljT, ljL = ctx.loopJumpTypes, ctx.loopJumpLabels
	for iv = 0, trips - 1 do
		ctx.locstantTypes[varId], ctx.locstantVals[varId] = CT.Number, if iv == 0 then fromN else fromN + iv * stepN
		local rec = recFix or iv == 0
		local eCh, lCh = if rec then ctx.exprChanges else nil, if rec then ctx.localChanges else nil
		CompilerFolding.foldConstants(ctx, bodyId, eCh, lCh, nil)
		local ij = ctx.loopJumpCount
		compileStat(ctx, bodyId)
		local contL = bc:emitLabel()
		for i = ij + 1, ctx.loopJumpCount do
			if ljT[i] == 1 then
				D.patchJump(ctx, statId, ljL[i], contL)
			end
		end
	end
	ctx.trialDepth -= 1
	D.patchLoopJumps(ctx, statId, oj, bc:emitLabel(), -1)
	ctx.loopDepth = ld - 1
	if ctx.locstantTypes[varId] ~= nil then
		ctx.locstantTypes[varId], ctx.locstantVals[varId] = CT.Unknown, nil
	end
	CompilerFolding.undoChanges(ct, cv, ctx.exprChanges, oldET)
	CompilerFolding.undoChanges(ctx.locstantTypes, ctx.locstantVals, ctx.localChanges, oldLT, ctx.vars)
	return true
end

return table.freeze({
	bind = bind,
	visitAstLocalNode = visitAstLocalNode,
	tryInlineCallExpr = tryInlineCallExpr,
	tryCompileUnrolledFor = tryCompileUnrolledFor,
})
