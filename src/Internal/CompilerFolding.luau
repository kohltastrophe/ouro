--!strict
--!optimize 2
--!native
-- Luau 0.750 ValueTracking, ConstantFolding, TableShape, and Utils (CompileSyntax flat-vector edition).
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local CompilerBuiltinFolding = require("./CompilerBuiltinFolding")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompileSyntax = require("./CompileSyntax")

type CompileTree = CompileSyntax.CompileTree
local GlobalState = CompilerBuiltins.GlobalState
local roundf, analyzeCallBuiltin, walkChildren =
	CompilerBuiltins.roundf, CompilerBuiltins.analyzeCallBuiltin, CompilerBuiltins.walkChildren
const CT_Unk = 0
const CT_Nil = 1
const CT_Bool = 2
const CT_Num = 3
const CT_Vecf = 5
const CT_Vecd = 6
const CT_Str = 7
const CT_Tbl = 8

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
const StatCompoundAdd = 55
const StatCompoundConcat = 62
const StatClass = 63
const ExprError = 78

local EMPTY_TYPES: { [string]: number }, EMPTY_VALS: { [string]: any } =
	table.freeze({}) :: any, table.freeze({}) :: any
local VEC_COMP: { [string]: number } =
	table.freeze({ x = 1, X = 1, y = 2, Y = 2, z = 3, Z = 3 } :: { [string]: number })
local TERM_K: { [number]: boolean } = table.freeze({
	[StatReturn] = true,
	[StatBreak] = true,
	[StatContinue] = true,
	[StatBlock] = true,
	[StatIf] = true,
})
local TableConstantKind = table.freeze({ NotConstant = 0, ConstantTable = 1 })

export type TableConstVal = CompilerBuiltins.TableConstVal
export type VariableTable = {
	init: { [number]: number },
	owner: { [number]: number },
	lastUsed: { [number]: number },
	written: { [number]: boolean },
	constant: { [number]: boolean },
	nonLexicalUse: { [number]: boolean },
}
export type TableShapePrediction = { arraySize: number, hashSize: number }
export type ChangeStack = {
	keys: { number },
	prevTypes: { number },
	prevVals: { any },
	prevConsts: { boolean }?,
	top: number,
}

local function createVariables(n: number): VariableTable
	local v: any = { init = table.create(n), owner = table.create(n), lastUsed = table.create(n) }
	v.written, v.constant, v.nonLexicalUse = table.create(n), table.create(n), table.create(n)
	return v
end
local function clearVariables(v: VariableTable, count: number?)
	if count ~= nil and count <= 512 then
		local init, owner, lastUsed, written, constant, nonLex =
			v.init, v.owner, v.lastUsed, v.written, v.constant, v.nonLexicalUse
		for i = 1, count do
			init[i], owner[i], lastUsed[i], written[i], constant[i], nonLex[i] = nil, nil, nil, nil, nil, nil
		end
	else
		table.clear(v.init)
		table.clear(v.owner)
		table.clear(v.lastUsed)
		table.clear(v.written)
		table.clear(v.constant)
		table.clear(v.nonLexicalUse)
	end
end
local function createChangeStack(withConsts: boolean): ChangeStack
	return { keys = {}, prevTypes = {}, prevVals = {}, prevConsts = if withConsts then {} else nil, top = 0 }
end
local function isTruthfulVal(ct: number, cv: any): boolean
	assert(ct ~= CT_Unk, "expected known constant")
	return ct ~= CT_Nil and not (ct == CT_Bool and cv == false)
end
local function isConstantTrue(ct: { [number]: number }, cv: { [number]: any }, id: number): boolean
	local t = ct[id]
	return t ~= nil and t ~= CT_Unk and isTruthfulVal(t, cv[id])
end
local function isConstantFalse(ct: { [number]: number }, cv: { [number]: any }, id: number): boolean
	local t = ct[id]
	return t ~= nil and t ~= CT_Unk and not isTruthfulVal(t, cv[id])
end

local function alwaysTerminates(tree: CompileTree, ct: any, cv: any, id: number, cache: any?): boolean
	if id == 0 then
		return false
	end
	local nodes = tree.nodes
	local d = nodes[id]
	if not d then
		return false
	end
	local k = d.x
	if k == StatReturn or k == StatBreak or k == StatContinue then
		return true
	elseif k ~= StatBlock and k ~= StatIf then
		return false
	elseif cache and cache[id] ~= nil then
		return cache[id]
	end
	local res = false
	if k == StatBlock then
		local lists = tree.lists
		local bl = d.y
		local bc = lists[bl]
		for i = bl + 1, bl + bc do
			local sid = lists[i]
			if TERM_K[nodes[sid].x] and alwaysTerminates(tree, ct, cv, sid, cache) then
				res = true
				break
			end
		end
	elseif isConstantTrue(ct, cv, d.y) then
		res = alwaysTerminates(tree, ct, cv, d.z, cache)
	else
		local eb = nodes[id + 1].x
		if eb ~= 0 then
			local tOk = isConstantFalse(ct, cv, d.y) or alwaysTerminates(tree, ct, cv, d.z, cache)
			res = tOk and alwaysTerminates(tree, ct, cv, eb, cache)
		end
	end
	if cache then
		cache[id] = res
	end
	return res
end

local function unwrapExprOfType(tree: CompileTree, cur: number, targetKind: number): number
	local nodes = tree.nodes
	while cur ~= 0 do
		local d = nodes[cur]
		local k = d.x
		if k == targetKind then
			return cur
		elseif k == ExprGroup or k == ExprTypeAssertion then
			cur = d.y
		else
			return 0
		end
	end
	return 0
end

local function assignMutable(globals: { [number]: number }, symMap: { [string]: number }, mutableGlobals: { string }?)
	if symMap["_G"] then
		globals[symMap["_G"]] = GlobalState.Mutable
	end
	if mutableGlobals then
		for _, name in mutableGlobals do
			if symMap[name] then
				globals[symMap[name]] = GlobalState.Mutable
			end
		end
	end
end

-- Hoisted module-level state for trackValuesAndAnalyzeO1 (zero per-compile closure/scratch allocations).
local tvTree: CompileTree = nil :: any
local tvNodes: { vector } = nil :: any
local tvLists: { number } = nil :: any
local tvStrings: { string } = nil :: any
local tvNumbers: { number } = nil :: any
local tvLFlags: { number } = nil :: any
local tvFuncRecs: { CompileSyntax.FunctionRecord } = nil :: any
local tvGlobals: { [number]: number } = nil :: any
local tvVInit: { [number]: number } = nil :: any
local tvVOwn: { [number]: number } = nil :: any
local tvVWrt: { [number]: boolean } = nil :: any
local tvVLast: { [number]: number } = nil :: any
local tvVNonLex: { [number]: boolean } = nil :: any
local tvBuiltins: { [number]: number } = nil :: any
local tvTblConsts: { [number]: number } = nil :: any
local tvShapes: { [number]: TableShapePrediction } = nil :: any
local tvFuncHasCalls: { [number]: boolean } = nil :: any
local tvFunctions: { number } = nil :: any
local tvExFuncs: { [number]: boolean }? = nil
local tvExVars: { number }? = nil
local tvDoO1, tvTrackEx, tvCheckEx, tvFIf, tvFWh, tvFTblCond = false, false, false, false, false, false
local tvGetfenvSym: number?, tvSetfenvSym: number? = nil, nil
local tvCurBlock, tvCurHasCalls, tvHasNative, tvGetfenvUsed = 0, false, false, false
local tvSetfenvUsed, tvHasTypeAliases, tvHasClasses = false, false, false
local tvHasTables, tvHasFields, tvHasLoops = false, false, false
local tvTables: { [number]: number } = {}
local tvFields: { [number]: { [number]: boolean } } = {}
local tvLoops: { [number]: number } = {}
local tvTblCands: { number } = {}
local tvFoundCalls: { number } = {}
local tvBiCtx: any = {
	tree = nil,
	globals = nil,
	variables = nil,
	options = nil,
	flags = nil,
	builtins = nil,
	disabledById = false,
}

local function tvGetShape(target: number): TableShapePrediction
	local sh = tvShapes[target]
	if sh == nil then
		sh = { arraySize = 0, hashSize = 0 }
		tvShapes[target] = sh
	end
	return sh
end

local function tvTrackShapeAssign(veId: number)
	if not tvHasTables then
		return
	end
	local vd = tvNodes[veId]
	local vk = vd.x
	if vk ~= ExprIndexName and vk ~= ExprIndexExpr then
		return
	end
	local ed = tvNodes[vd.y]
	local target = if ed.x == ExprLocal then tvTables[ed.y] else nil
	if not target then
		return
	elseif vk == ExprIndexName then
		local tf = tvFields[target]
		if tf == nil then
			tf = {}
			tvFields[target] = tf
			tvHasFields = true
		end
		if not tf[vd.z] then
			tf[vd.z] = true
			tvGetShape(target).hashSize += 1
		end
	else
		local idxId, sh = vd.z, tvGetShape(target)
		local id = tvNodes[idxId]
		local ik = id.x
		if ik == ExprConstantNumber and tvNumbers[id.y] == sh.arraySize + 1 then
			sh.arraySize += 1
		elseif ik == ExprLocal and sh.arraySize == 0 and tvHasLoops and tvLoops[id.y] then
			sh.arraySize = tvLoops[id.y]
		end
	end
end

local function tvPushL(varId: number, initId: number, ownerId: number)
	tvVInit[varId], tvVOwn[varId], tvVLast[varId] = initId, ownerId, 0
end

local function tvWriteVar(cur: number)
	while cur ~= 0 do
		local d = tvNodes[cur]
		local k = d.x
		if k == ExprLocal then
			local lid = d.y
			if tvVOwn[lid] == nil then
				tvVOwn[lid], tvVInit[lid] = 0, 0
			end
			tvVWrt[lid], tvVLast[lid] = true, cur
			tvVNonLex[lid] = tvVNonLex[lid] or d.z ~= 0 or bit32.btest(tvLFlags[lid], 2)
			return
		elseif k == ExprGlobal then
			tvGlobals[d.y] = GlobalState.Written
			return
		elseif k == ExprGroup or k == ExprTypeAssertion or k == ExprInstantiate then
			cur = d.y
		else
			return
		end
	end
end

local function tvMarkEsc(eid: number)
	while eid ~= 0 do
		local d = tvNodes[eid]
		local k = d.x
		if k == ExprLocal then
			tvTblConsts[d.y] = 0
			return
		elseif k == ExprGroup or k == ExprTypeAssertion or k == ExprInstantiate then
			eid = d.y
		elseif k == ExprIfElse then
			tvMarkEsc(d.z)
			eid = tvNodes[eid + 1].x
		elseif k == ExprBinaryAnd or k == ExprBinaryOr then
			tvMarkEsc(d.y)
			eid = d.z
		else
			return
		end
	end
end

local function tvMarkEscList(listId: number, maxC: number?)
	local n = tvLists[listId]
	local cnt = if maxC and maxC < n then maxC else n
	for i = listId + 1, listId + cnt do
		tvMarkEsc(tvLists[i])
	end
end

local function tvMarkEscIdx(eid: number)
	local d = tvNodes[eid]
	local k = d.x
	if k == ExprIndexName or k == ExprIndexExpr then
		tvMarkEsc(d.y)
	end
end

local function tvWriteTarget(eid: number, shape: boolean)
	tvWriteVar(eid)
	if tvDoO1 then
		if shape then
			tvTrackShapeAssign(eid)
		end
		tvMarkEscIdx(eid)
	end
end

local tvVisitStat: (number) -> ()
local tvVisitExpr: (number) -> ()

local function tvVisitList(listId: number)
	local n = tvLists[listId]
	for i = listId + 1, listId + n do
		tvVisitExpr(tvLists[i])
	end
end

local function tvVisitCondLocal(condId: number, cl: number, flag: boolean, initId: number)
	if cl ~= 0 then
		if flag then
			tvPushL(cl, initId, 0)
		end
		if tvDoO1 and tvFTblCond then
			tvMarkEsc(condId)
		end
	end
end

function tvVisitExpr(nodeId: number)
	if nodeId == 0 then
		return
	end
	local d = tvNodes[nodeId]
	local k = d.x
	while k == ExprIndexName do
		nodeId = d.y
		d = tvNodes[nodeId]
		k = d.x
	end
	if k >= ExprConstantNil and k <= ExprConstantString then
		return
	end
	if k == ExprLocal then
		local lid = d.y
		if tvVOwn[lid] == nil then
			tvVOwn[lid], tvVInit[lid] = 0, 0
		end
		tvVLast[lid] = nodeId
		tvVNonLex[lid] = tvVNonLex[lid] or d.z ~= 0 or (tvCheckEx and bit32.btest(tvLFlags[lid], 2))
	elseif k >= ExprBinaryAdd and k <= ExprBinaryOr then
		if tvDoO1 and k < ExprBinaryCompareNe then
			tvMarkEsc(d.y)
			tvMarkEsc(d.z)
		end
		tvVisitExpr(d.y)
		tvVisitExpr(d.z)
	elseif k == ExprCall or k == ExprMethodCall or k == ExprTableCall then
		tvCurHasCalls = true
		if tvDoO1 then
			tvMarkEscList(d.z)
			if k == ExprMethodCall then
				tvMarkEscIdx(d.y)
			end
		end
		tvVisitExpr(d.y)
		tvVisitList(d.z)
		if tvDoO1 and k ~= ExprMethodCall then
			analyzeCallBuiltin(tvBiCtx, nodeId, d)
			if tvBuiltins[nodeId] then
				tvFoundCalls[#tvFoundCalls + 1] = nodeId
			end
		end
	elseif k == ExprIndexExpr then
		if tvDoO1 then
			tvMarkEsc(d.z)
		end
		tvVisitExpr(d.y)
		tvVisitExpr(d.z)
	elseif k == ExprGlobal then
		tvGetfenvUsed = tvGetfenvUsed or d.y == tvGetfenvSym
		tvSetfenvUsed = tvSetfenvUsed or d.y == tvSetfenvSym
	elseif k == ExprTable then
		local lid = d.y
		local n = tvLists[lid]
		for i = 0, n - 1 do
			local base = lid + i * 3
			local key = tvLists[base + 2]
			local val = tvLists[base + 3]
			if tvDoO1 then
				if key ~= 0 then
					tvMarkEsc(key)
				end
				tvMarkEsc(val)
			end
			if key ~= 0 then
				tvVisitExpr(key)
			end
			tvVisitExpr(val)
		end
	elseif
		k == ExprGroup
		or k == ExprTypeAssertion
		or k == ExprInstantiate
		or (k >= ExprUnaryNot and k <= ExprUnaryLen)
	then
		tvVisitExpr(d.y)
	elseif k == ExprFunction then
		local prev = tvCurHasCalls
		tvCurHasCalls = false
		local fnRec = tvFuncRecs[d.z]
		if fnRec.self ~= 0 then
			tvPushL(fnRec.self, 0, 0)
		end
		local aList = fnRec.args
		local ac = tvLists[aList]
		for i = aList + 1, aList + ac do
			tvPushL(tvLists[i], 0, 0)
		end
		tvVisitStat(d.y)
		tvFunctions[#tvFunctions + 1] = nodeId
		tvFuncHasCalls[nodeId], tvCurHasCalls = tvCurHasCalls, prev or tvCurHasCalls
		tvHasNative = tvHasNative or fnRec.native
	elseif k == ExprIfElse then
		local d2 = tvNodes[nodeId + 1]
		tvVisitExpr(d.y)
		tvVisitCondLocal(d.y, d2.y, tvFIf, d.y)
		tvVisitExpr(d.z)
		tvVisitExpr(d2.x)
	elseif k == ExprInterpString then
		tvVisitList(d.z)
	end
end

function tvVisitStat(nodeId: number)
	if nodeId == 0 then
		return
	end
	local d = tvNodes[nodeId]
	if not d then
		return
	end
	local k = d.x
	if k == StatBreak or k == StatContinue then
		return
	elseif k == StatTypeAlias then
		tvHasTypeAliases = true
		return
	end
	if k == StatBlock then
		local old = tvCurBlock
		tvCurBlock = nodeId
		local bl = d.y
		local bc = tvLists[bl]
		for i = bl + 1, bl + bc do
			tvVisitStat(tvLists[i])
		end
		tvCurBlock = old
	elseif k == StatLocal then
		local vList, eList = d.y, d.z
		local vc, ec = tvLists[vList], tvLists[eList]
		if tvDoO1 and vc == 1 and ec == 1 then
			local valId, tblId = tvLists[eList + 1], 0
			local vd = tvNodes[valId]
			local vk = vd.x
			if vk == ExprTable then
				tblId = valId
			elseif vk == ExprCall or vk == ExprTableCall then
				local argsL = vd.z
				if tvLists[argsL] == 2 then
					local fd = tvNodes[vd.y]
					if
						fd.x == ExprGlobal
						and tvStrings[fd.y] == "setmetatable"
						and tvNodes[tvLists[argsL + 1]].x == ExprTable
					then
						tblId = tvLists[argsL + 1]
					end
				end
			end
			if tblId ~= 0 and tvLists[tvNodes[tblId].y] == 0 then
				tvTables[tvLists[vList + 1]] = tblId
				tvHasTables = true
			end
		end
		if tvDoO1 and math.min(vc, ec) > 0 then
			tvMarkEscList(eList, math.min(vc, ec))
		end
		tvVisitList(eList)
		for i = 1, vc do
			local vid = tvLists[vList + i]
			local initId = if i <= ec then tvLists[eList + i] else 0
			tvPushL(vid, initId, tvCurBlock)
			if tvTrackEx and bit32.btest(tvLFlags[vid], 2) then
				local exVars = tvExVars
				if exVars ~= nil then
					exVars[#exVars + 1] = vid
				end
			end
			if tvDoO1 and initId ~= 0 and not tvVWrt[vid] and tvTblConsts[vid] == nil then
				if unwrapExprOfType(tvTree, initId, ExprTable) ~= 0 then
					tvTblCands[#tvTblCands + 1] = vid
				end
			end
		end
	elseif k == StatIf then
		local d2 = tvNodes[nodeId + 1]
		tvVisitExpr(d.y)
		tvVisitCondLocal(d.y, d2.y, tvFIf, d.y)
		tvVisitStat(d.z)
		if d2.x ~= 0 then
			tvVisitStat(d2.x)
		end
	elseif k == StatExpr then
		tvVisitExpr(d.y)
	elseif k == StatReturn then
		if tvDoO1 then
			tvMarkEscList(d.y)
		end
		tvVisitList(d.y)
	elseif k == StatAssign then
		local vList, eList = d.y, d.z
		local vc = tvLists[vList]
		for i = vList + 1, vList + vc do
			local ve = tvLists[i]
			tvWriteTarget(ve, true)
			tvVisitExpr(ve)
		end
		if tvDoO1 then
			tvMarkEscList(eList)
		end
		tvVisitList(eList)
	elseif k >= StatCompoundAdd and k <= StatCompoundConcat then
		tvWriteTarget(d.y, false)
		if tvDoO1 then
			tvMarkEsc(d.y)
			tvMarkEsc(d.z)
		end
		tvVisitExpr(d.y)
		tvVisitExpr(d.z)
	elseif k == StatFor then
		local d2 = tvNodes[nodeId + 1]
		tvPushL(d.y, 0, 0)
		if tvDoO1 and d2.y == 0 then
			local fd, td = tvNodes[d.z], tvNodes[d2.x]
			if fd.x == ExprConstantNumber and td.x == ExprConstantNumber then
				local tv = tvNumbers[td.y]
				if tvNumbers[fd.y] == 1.0 and tv >= 1.0 and tv <= 16.0 then
					tvLoops[d.y] = math.floor(tv)
					tvHasLoops = true
				end
			end
		end
		tvVisitExpr(d.z)
		tvVisitExpr(d2.x)
		if d2.y ~= 0 then
			tvVisitExpr(d2.y)
		end
		tvVisitStat(d2.z)
	elseif k == StatForIn then
		local vList, eList = d.y, d.z
		local vc = tvLists[vList]
		for i = vList + 1, vList + vc do
			tvPushL(tvLists[i], 0, 0)
		end
		if tvDoO1 then
			tvMarkEscList(eList)
		end
		tvVisitList(eList)
		tvVisitStat(tvNodes[nodeId + 1].x)
	elseif k == StatWhile then
		tvVisitExpr(d.y)
		tvVisitCondLocal(d.y, tvNodes[nodeId + 1].x, tvFWh, 0)
		tvVisitStat(d.z)
	elseif k == StatRepeat then
		tvVisitStat(d.z)
		tvVisitExpr(d.y)
	elseif k == StatFunction then
		tvWriteTarget(d.y, true)
		tvVisitExpr(d.y)
		tvVisitExpr(d.z)
	elseif k == StatLocalFunction then
		tvPushL(d.y, d.z, tvCurBlock)
		if bit32.btest(tvLFlags[d.y], 2) then
			tvVNonLex[d.y] = true
			if tvTrackEx then
				local exFuncs, exVars = tvExFuncs, tvExVars
				if exFuncs ~= nil then
					exFuncs[d.y] = true
					if exVars ~= nil then
						exVars[#exVars + 1] = d.y
					end
				end
			end
		end
		tvVisitExpr(d.z)
	elseif k == StatClass then
		tvHasClasses = true
		local cls = tvTree.classes[d.y]
		if cls.declModifier == 0 then
			tvWriteTarget(cls.exprName, false)
			tvVisitExpr(cls.exprName)
		end
		walkChildren(tvTree, nodeId, k, tvVisitExpr, tvVisitStat)
	else
		walkChildren(tvTree, nodeId, k, tvVisitExpr, tvVisitStat)
	end
end

local tvActive, fcActive = false, false
local function clearTvRefs()
	tvActive = false
	local n: any = nil
	tvTree, tvNodes, tvLists, tvStrings, tvNumbers, tvLFlags, tvFuncRecs = n, n, n, n, n, n, n
	tvGlobals, tvVInit, tvVOwn, tvVWrt, tvVLast, tvVNonLex = n, n, n, n, n, n
	tvBuiltins, tvTblConsts, tvShapes, tvFuncHasCalls, tvFunctions = n, n, n, n, n
	tvExFuncs, tvExVars = nil, nil
	tvBiCtx.tree, tvBiCtx.globals, tvBiCtx.variables, tvBiCtx.options, tvBiCtx.flags, tvBiCtx.builtins =
		nil, nil, nil, nil, nil, nil
end

local function trackValuesAndAnalyzeO1(ctx: any, doO1: boolean): ({ number }, boolean)
	tvActive = true
	local tree: CompileTree = ctx.tree
	tvTree = tree
	tvNodes, tvLists, tvStrings, tvNumbers = tree.nodes, tree.lists, tree.strings, tree.numbers
	tvLFlags, tvFuncRecs = tree.localFlags, tree.functions
	local globals, vars, fl = ctx.globals, ctx.vars, ctx.flags
	tvGlobals = globals
	tvVInit, tvVOwn, tvVWrt, tvVLast, tvVNonLex = vars.init, vars.owner, vars.written, vars.lastUsed, vars.nonLexicalUse
	tvDoO1 = doO1
	tvTrackEx, tvCheckEx = fl.LuauOptimizeExportTable == true, fl.LuauExportValueSyntax == true
	tvExFuncs = if tvTrackEx then ctx.exports.exportedFunctions else nil
	tvExVars = if tvTrackEx then ctx.exports.exportedVariables else nil
	tvFIf, tvFWh = fl.LuauExperimentalIfLocalSyntax == true, fl.LuauExperimentalWhileLocalSyntax == true
	tvFTblCond = fl.LuauCompileTableFoldConditionLocals == true
	local strByName = tree.stringByName
	tvGetfenvSym, tvSetfenvSym = strByName["getfenv"], strByName["setfenv"]
	tvBuiltins, tvTblConsts, tvShapes = ctx.builtins, ctx.tableConstants, ctx.tableShapes
	tvFuncHasCalls = ctx.funcHasCalls
	local fns: { number } = ctx.funcNodeIds
	if fns == nil then
		fns = {}
		ctx.funcNodeIds = fns
	elseif #fns > 0 then
		table.clear(fns)
	end
	tvFunctions = fns
	tvCurBlock, tvCurHasCalls, tvHasNative, tvGetfenvUsed = 0, false, false, false
	tvSetfenvUsed, tvHasTypeAliases, tvHasClasses = false, false, false
	tvHasTables, tvHasFields, tvHasLoops = false, false, false
	if doO1 then
		tvBiCtx.tree, tvBiCtx.globals, tvBiCtx.variables = tree, globals, vars
		tvBiCtx.options, tvBiCtx.flags, tvBiCtx.builtins, tvBiCtx.disabledById = ctx.opts, fl, tvBuiltins, false
	end

	tvVisitStat(ctx.rootId)

	local lc = tree.localCount
	if tvHasTables then
		if lc > 512 then
			tvTables = {}
		else
			for i = 1, lc do
				tvTables[i] = nil
			end
		end
	end
	if tvHasFields then
		table.clear(tvFields)
	end
	if tvHasLoops then
		if lc > 512 then
			tvLoops = {}
		else
			for i = 1, lc do
				tvLoops[i] = nil
			end
		end
	end

	if doO1 then
		local nCands = #tvTblCands
		if nCands > 0 then
			for i = 1, nCands do
				local lid = tvTblCands[i]
				tvTblCands[i] = nil
				tvTblConsts[lid] = if tvVOwn[lid] ~= nil
						and not tvVWrt[lid]
						and tvTblConsts[lid] == nil
					then TableConstantKind.ConstantTable
					else tvTblConsts[lid]
			end
		end
		local nCalls = #tvFoundCalls
		if nCalls > 0 then
			local disList = ctx.opts.disabledBuiltins
			local disSet = if disList
				then CompilerBuiltins.buildDisabledSet(disList, tree, globals, ctx.opts, fl)
				else nil
			local anyBi = false
			for i = 1, nCalls do
				local callId = tvFoundCalls[i]
				tvFoundCalls[i] = nil
				local bObj, bMeth = CompilerBuiltins.getBuiltin(tvNodes[callId].y, tree, globals, vars)
				if
					not bMeth
					or (disSet and CompilerBuiltins.isBuiltinDisabled(disSet, bObj, bMeth, tvBuiltins[callId]))
				then
					tvBuiltins[callId] = nil
				else
					anyBi = true
				end
			end
			ctx.hasBuiltins = anyBi
		end
		ctx.getfenvUsed, ctx.setfenvUsed = tvGetfenvUsed, tvSetfenvUsed
	end
	local hasNative = tvHasNative
	ctx.hasTypeAliases, ctx.hasClasses = tvHasTypeAliases, tvHasClasses
	clearTvRefs()
	return fns, hasNative
end

local function numIdent(a: number, b: number): boolean
	return a == b and (a ~= 0 or (1 / a) == (1 / b))
end
local function constEq(t1: number, v1: any, t2: number, v2: any): boolean
	if t1 ~= t2 then
		return false
	elseif t1 == CT_Nil then
		return true
	elseif t1 == CT_Vecf or t1 == CT_Vecd then
		local a, b = v1 :: { number }, v2 :: { number }
		return a[1] == b[1] and a[2] == b[2] and a[3] == b[3] and a[4] == b[4]
	end
	return v1 == v2
end
local function constIdent(t1: number, v1: any, t2: number, v2: any): boolean
	if t1 ~= t2 then
		return false
	elseif t1 == CT_Num then
		return numIdent(v1 :: number, v2 :: number)
	elseif t1 == CT_Vecf or t1 == CT_Vecd then
		local a, b = v1 :: { number }, v2 :: { number }
		return numIdent(a[1], b[1]) and numIdent(a[2], b[2]) and numIdent(a[3], b[3]) and numIdent(a[4], b[4])
	end
	return constEq(t1, v1, t2, v2)
end

local function foldUnaryVal(k: number, at: number, av: any): (number, any)
	assert(at ~= CT_Unk, "expected known constant")
	if k == ExprUnaryNot then
		return CT_Bool, not isTruthfulVal(at, av)
	elseif k == ExprUnaryMinus then
		if at == CT_Num then
			return CT_Num, -(av :: number)
		elseif at == CT_Vecf or at == CT_Vecd then
			local v = av :: { number }
			local res = if at == CT_Vecf
				then { roundf(-v[1]), roundf(-v[2]), roundf(-v[3]), roundf(-v[4]) }
				else { -v[1], -v[2], -v[3], -v[4] }
			return at, res
		end
	elseif k == ExprUnaryLen and at == CT_Str then
		return CT_Num, #(av :: string)
	end
	return CT_Unk, nil
end

local function evalVecComp(k: number, dbl: boolean, a: number, b: number): number
	if k == ExprBinaryAdd then
		return a + b
	elseif k == ExprBinarySub then
		return a - b
	elseif k == ExprBinaryMul then
		return a * b
	elseif k == ExprBinaryDiv then
		return a / b
	end
	return if dbl then math.floor(a / b) else math.floor(roundf(a / b))
end
local function vecExpand(vec: { number }?, val: any, dbl: boolean): (number, number, number, number)
	if vec then
		return vec[1], vec[2], vec[3], vec[4]
	end
	local s = if dbl then val :: number else roundf(val :: number)
	return s, s, s, s
end
local function foldBinaryVec(k: number, dbl: boolean, lt: number, lv: any, rt: number, rv: any): (number, any)
	local vt, isAS = if dbl then CT_Vecd else CT_Vecf, k == ExprBinaryAdd or k == ExprBinarySub
	local lvec: { number }?, rvec: { number }? = if lt == vt then lv else nil, if rt == vt then rv else nil
	local bothV = lvec ~= nil and rvec ~= nil
	if (isAS and not bothV) or (not bothV and not ((lvec and rt == CT_Num) or (rvec and lt == CT_Num))) then
		return CT_Unk, nil
	end
	local l1, l2, l3, l4 = vecExpand(lvec, lv, dbl)
	local r1, r2, r3, r4 = vecExpand(rvec, rv, dbl)
	local w = evalVecComp(k, dbl, l4, r4)
	w = if dbl then w else roundf(w)
	if not isAS and w ~= 0.0 and not ((lvec ~= nil and l4 ~= 0.0) or (rvec ~= nil and r4 ~= 0.0)) then
		return CT_Unk, nil
	end
	local x, y, z = evalVecComp(k, dbl, l1, r1), evalVecComp(k, dbl, l2, r2), evalVecComp(k, dbl, l3, r3)
	return vt, if dbl then { x, y, z, w } else { roundf(x), roundf(y), roundf(z), w }
end

local function foldBinaryVal(k: number, lt: number, lv: any, rt: number, rv: any): (number, any)
	assert(lt ~= CT_Unk, "expected known lhs constant")
	if k <= ExprBinaryFloorDiv then
		if lt == CT_Num and rt == CT_Num then
			local l, r = lv :: number, rv :: number
			if k == ExprBinaryAdd then
				return CT_Num, l + r
			elseif k == ExprBinarySub then
				return CT_Num, l - r
			elseif k == ExprBinaryMul then
				return CT_Num, l * r
			elseif k == ExprBinaryDiv then
				return CT_Num, l / r
			else
				return CT_Num, math.floor(l / r)
			end
		elseif lt == CT_Vecf or rt == CT_Vecf or lt == CT_Vecd or rt == CT_Vecd then
			return foldBinaryVec(k, lt == CT_Vecd or rt == CT_Vecd, lt, lv, rt, rv)
		end
	elseif (k == ExprBinaryMod or k == ExprBinaryPow) and lt == CT_Num and rt == CT_Num then
		return CT_Num, if k == ExprBinaryMod then (lv :: number) % (rv :: number) else (lv :: number) ^ (rv :: number)
	elseif k == ExprBinaryConcat and lt == CT_Str and rt == CT_Str and #(lv :: string) + #(rv :: string) <= 4096 then
		return CT_Str, (lv :: string) .. (rv :: string)
	elseif k == ExprBinaryCompareNe or k == ExprBinaryCompareEq then
		local libT = (lt == CT_Tbl and (lv :: TableConstVal).fromLibrary)
			or (rt == CT_Tbl and (rv :: TableConstVal).fromLibrary)
		if rt == CT_Unk or libT then
			return CT_Unk, nil
		elseif lt == rt and (lt == CT_Vecf or lt == CT_Vecd) then
			local v1, v2 = lv :: { number }, rv :: { number }
			if v1[1] == v2[1] and v1[2] == v2[2] and v1[3] == v2[3] and v1[4] ~= v2[4] then
				return CT_Unk, nil
			end
		end
		local eq = constEq(lt, lv, rt, rv)
		return CT_Bool, if k == ExprBinaryCompareEq then eq else not eq
	elseif k >= ExprBinaryCompareLt and k <= ExprBinaryCompareGe and lt == CT_Num and rt == CT_Num then
		local l, r = lv :: number, rv :: number
		if k == ExprBinaryCompareLt then
			return CT_Bool, l < r
		elseif k == ExprBinaryCompareLe then
			return CT_Bool, l <= r
		elseif k == ExprBinaryCompareGt then
			return CT_Bool, l > r
		else
			return CT_Bool, l >= r
		end
	elseif k == ExprBinaryAnd or k == ExprBinaryOr then
		local useL = isTruthfulVal(lt, lv) == (k == ExprBinaryOr)
		return if useL then lt else rt, if useL then lv else rv
	end
	return CT_Unk, nil
end

local function pushChange(ch: ChangeStack, key: number, pt: number, pv: any, pc: boolean?)
	local top = ch.top + 1
	ch.top, ch.keys[top], ch.prevTypes[top], ch.prevVals[top] = top, key, pt, pv
	if ch.prevConsts then
		ch.prevConsts[top] = pc == true
	end
end
local function undoChanges(mt: any, mv: any, st: ChangeStack, target: number, vars: VariableTable?)
	local keys, pt, pv, pc, vc = st.keys, st.prevTypes, st.prevVals, st.prevConsts, if vars then vars.constant else nil
	for i = st.top, target + 1, -1 do
		local k = keys[i]
		mt[k], mv[k] = pt[i], pv[i]
		if vc and pc then
			vc[k] = pc[i]
		end
	end
	st.top = target
end
local function recordConstVal(mt: any, mv: any, ch: ChangeStack?, key: number, ct: number, cv: any)
	local pt = mt[key]
	if pt == nil or pt == CT_Unk then
		if ct == CT_Unk then
			return
		end
		if ch then
			pushChange(ch, key, CT_Unk, nil)
		end
	else
		local pv = mv[key]
		if constIdent(pt, pv, ct, cv) then
			return
		end
		if ch then
			pushChange(ch, key, pt, pv)
		end
	end
	mt[key], mv[key] = ct, cv
end

local fcTree: CompileTree = nil :: any
local fcNodes: { vector } = nil :: any
local fcLists: { number } = nil :: any
local fcStrings: { string } = nil :: any
local fcNumbers: { number } = nil :: any
local fcCT: any = nil
local fcCV: any = nil
local fcLocT: any = nil
local fcLocV: any = nil
local fcVOwn: any = nil
local fcVWrt: any = nil
local fcVInit: any = nil
local fcVConst: any = nil
local fcBiMap: any = nil
local fcFoldLibK: any = nil
local fcCb: ((string, string) -> any)? = nil
local fcTblConsts: any = nil
local fcGlobals: any = nil
local fcECh: ChangeStack? = nil
local fcLCh: ChangeStack? = nil
local fcFnReadTbl: any = nil
local fcTableLocals: { [number]: TableConstVal } = nil :: any
local fcBiTypes: { number } = nil :: any
local fcBiVals: { any } = nil :: any
local fcVecDbl, fcRecFix, fcExpIf, fcWasEmpty, fcDirectWrite, fcTblDirty, fcCurReadTbl, fcUsedBi =
	false, false, false, false, false, false, false, false
local fcBiTop = 0

local function clearFcRefs()
	fcTree, fcNodes, fcLists, fcStrings, fcNumbers = nil :: any, nil :: any, nil :: any, nil :: any, nil :: any
	fcCT, fcCV, fcLocT, fcLocV, fcVOwn, fcVWrt, fcVInit, fcVConst = nil, nil, nil, nil, nil, nil, nil, nil
	fcBiMap, fcFoldLibK, fcCb, fcTblConsts, fcGlobals = nil, nil, nil, nil, nil
	fcECh, fcLCh, fcFnReadTbl = nil, nil, nil
	fcTableLocals, fcBiTypes, fcBiVals = nil :: any, nil :: any, nil :: any
	fcTblDirty, fcCurReadTbl, fcUsedBi, fcBiTop = false, false, false, 0
end

local function fcInvokeCb(cb: (string, string) -> any, gname: string, iname: string): (number, any)
	local sTree, sNodes, sLists, sStrings, sNumbers = fcTree, fcNodes, fcLists, fcStrings, fcNumbers
	local sCT, sCV, sLocT, sLocV = fcCT, fcCV, fcLocT, fcLocV
	local sVOwn, sVWrt, sVInit, sVConst = fcVOwn, fcVWrt, fcVInit, fcVConst
	local sBiMap, sFoldLibK, sCb, sTblConsts, sGlobals = fcBiMap, fcFoldLibK, fcCb, fcTblConsts, fcGlobals
	local sECh, sLCh, sFnReadTbl = fcECh, fcLCh, fcFnReadTbl
	local sTableLocals, sBiTypes, sBiVals = fcTableLocals, fcBiTypes, fcBiVals
	local sVecDbl, sRecFix, sExpIf, sWasEmpty, sDirectWrite, sTblDirty, sCurReadTbl, sUsedBi, sBiTop =
		fcVecDbl, fcRecFix, fcExpIf, fcWasEmpty, fcDirectWrite, fcTblDirty, fcCurReadTbl, fcUsedBi, fcBiTop
	local ok, res = pcall(cb, gname, iname)
	if not ok then
		clearFcRefs()
		error(res, 0)
	end
	fcTree, fcNodes, fcLists, fcStrings, fcNumbers = sTree, sNodes, sLists, sStrings, sNumbers
	fcCT, fcCV, fcLocT, fcLocV = sCT, sCV, sLocT, sLocV
	fcVOwn, fcVWrt, fcVInit, fcVConst = sVOwn, sVWrt, sVInit, sVConst
	fcBiMap, fcFoldLibK, fcCb, fcTblConsts, fcGlobals = sBiMap, sFoldLibK, sCb, sTblConsts, sGlobals
	fcECh, fcLCh, fcFnReadTbl = sECh, sLCh, sFnReadTbl
	fcTableLocals, fcBiTypes, fcBiVals = sTableLocals, sBiTypes, sBiVals
	fcVecDbl, fcRecFix, fcExpIf, fcWasEmpty, fcDirectWrite, fcTblDirty, fcCurReadTbl, fcUsedBi, fcBiTop =
		sVecDbl, sRecFix, sExpIf, sWasEmpty, sDirectWrite, sTblDirty, sCurReadTbl, sUsedBi, sBiTop
	return CompilerBuiltins.fromCompileConstantRaw(res, sVecDbl)
end

local function fcRecLocal(varId: number, ct: number, cv: any, newConst: boolean)
	local wasConst = fcVConst[varId] == true
	fcVConst[varId] = newConst
	if not newConst and ct == CT_Unk and fcWasEmpty then
		return
	end
	local pt = fcLocT[varId]
	local hadPrev = pt ~= nil and pt ~= CT_Unk
	local pv = if hadPrev then fcLocV[varId] else nil
	local changed = if not hadPrev then ct ~= CT_Unk else not constIdent(pt, pv, ct, cv)
	if changed or wasConst ~= newConst then
		if fcLCh then
			pushChange(fcLCh, varId, if hadPrev then pt else CT_Unk, pv, wasConst)
		end
		if changed then
			fcLocT[varId], fcLocV[varId] = ct, cv
		end
	end
end

local function fcBindLocal(varId: number, ct: number, cv: any)
	if ct == CT_Tbl then
		fcRecLocal(varId, CT_Unk, nil, false)
		if fcTblConsts[varId] == TableConstantKind.ConstantTable then
			fcTableLocals[varId], fcTblDirty = cv :: TableConstVal, true
		end
	else
		fcRecLocal(varId, ct, cv, ct ~= CT_Unk)
	end
end

local function fcClearExpr(nodeId: number)
	if not fcWasEmpty then
		local ot = fcCT[nodeId]
		if ot ~= nil and ot ~= CT_Unk then
			recordConstVal(fcCT, fcCV, fcECh, nodeId, CT_Unk, nil)
		end
	end
end

local fcAnalyzeExpr: (number) -> (number, any)
local fcVisitStat: (number) -> ()

local function fcVisitList(listId: number)
	local n = fcLists[listId]
	for i = listId + 1, listId + n do
		fcAnalyzeExpr(fcLists[i])
	end
end

local function fcComputeExpr(nodeId: number, k: number, d: vector): (number, any)
	if k >= ExprBinaryAdd and k <= ExprBinaryOr then
		local lt, lv_ = fcAnalyzeExpr(d.y)
		local rt, rv = fcAnalyzeExpr(d.z)
		if lt ~= CT_Unk and (rt ~= CT_Unk or k == ExprBinaryAnd or k == ExprBinaryOr) then
			return foldBinaryVal(k, lt, lv_, rt, rv)
		end
	elseif k == ExprIndexName then
		local vt, vv = fcAnalyzeExpr(d.y)
		local iname = fcStrings[d.z]
		if vt == CT_Unk then
			if fcFoldLibK ~= nil then
				local ed = fcNodes[d.y]
				if ed.x == ExprGlobal then
					local gsym = ed.y
					if (if fcGlobals ~= nil then (fcGlobals[gsym] or 0) else 0) == 0 then
						local gname, rt: number, rv: any = fcStrings[gsym], CT_Unk, nil
						if gname == "math" and fcFoldLibK[-1] then
							rt, rv = CompilerBuiltinFolding.foldBuiltinMathRaw(iname)
						end
						if rt == CT_Unk and fcCb and fcFoldLibK[gsym] == true then
							rt, rv = fcInvokeCb(fcCb, gname, iname)
						end
						return rt, rv
					end
				end
			end
		elseif (vt == CT_Vecf or vt == CT_Vecd) and VEC_COMP[iname] then
			return CT_Num, (vv :: { number })[VEC_COMP[iname]]
		elseif vt == CT_Tbl and (vv :: TableConstVal).types[iname] ~= nil then
			return (vv :: TableConstVal).types[iname], (vv :: TableConstVal).vals[iname]
		end
	elseif k == ExprCall or k == ExprMethodCall or k == ExprTableCall then
		local bfid = if fcBiMap then fcBiMap[nodeId] else nil
		fcAnalyzeExpr(d.y)
		local argsL = d.z
		if bfid and bfid ~= 0 then
			local ac = fcLists[argsL]
			local base, ok = fcBiTop, true
			fcBiTop = base + ac
			for i = 1, ac do
				local act, acv = fcAnalyzeExpr(fcLists[argsL + i])
				if act == CT_Unk or act == CT_Tbl then
					ok = false
				elseif ok then
					fcBiTypes[base + i], fcBiVals[base + i], fcUsedBi = act, acv, true
				end
			end
			fcBiTop = base
			if ok then
				return CompilerBuiltinFolding.foldBuiltinRaw(bfid, fcBiTypes, fcBiVals, ac, fcVecDbl, base)
			end
			return CT_Unk, nil
		end
		fcVisitList(argsL)
	elseif k == ExprIndexExpr then
		local vt, vv = fcAnalyzeExpr(d.y)
		local it, iv = fcAnalyzeExpr(d.z)
		if vt == CT_Tbl and it == CT_Str and #(iv :: string) > 0 then
			local tv = vv :: TableConstVal
			if tv.types[iv :: string] ~= nil then
				return tv.types[iv :: string], tv.vals[iv :: string]
			end
		end
	elseif k == ExprTable then
		local lid = d.y
		local itemCount = fcLists[lid]
		if itemCount == 0 then
			return CT_Tbl, { types = EMPTY_TYPES, vals = EMPTY_VALS, fromLibrary = false }
		end
		local tmap: { [string]: number }?, vmap: { [string]: any }? = nil, nil
		local uniqueKeys, canBeConst = 0, true
		for i = 0, itemCount - 1 do
			local base = lid + i * 3
			local key = fcLists[base + 2]
			local val = fcLists[base + 3]
			local vt, vv = fcAnalyzeExpr(val)
			local kt: number, kv: any = CT_Unk, nil
			if key ~= 0 then
				kt, kv = fcAnalyzeExpr(key)
			end
			local okIt = canBeConst
				and key ~= 0
				and kt == CT_Str
				and #(kv :: string) > 0
				and vt ~= CT_Unk
				and vt ~= CT_Tbl
			if okIt then
				if tmap == nil then
					tmap, vmap = {}, {}
				end
				local ks, tm, vm = kv :: string, tmap :: { [string]: number }, vmap :: { [string]: any }
				uniqueKeys += if tm[ks] == nil then 1 else 0
				tm[ks], vm[ks] = vt, vv
			else
				canBeConst = false
			end
		end
		if canBeConst and uniqueKeys == itemCount and tmap ~= nil then
			return CT_Tbl, { types = tmap, vals = vmap, fromLibrary = false }
		end
	elseif k >= ExprUnaryNot and k <= ExprUnaryLen then
		local at, av = fcAnalyzeExpr(d.y)
		if at ~= CT_Unk then
			return foldUnaryVal(k, at, av)
		end
	elseif k == ExprFunction then
		local prev = fcCurReadTbl
		fcCurReadTbl = false
		fcVisitStat(d.y)
		if fcCurReadTbl and fcFnReadTbl ~= nil then
			fcFnReadTbl[nodeId] = true
		end
		fcCurReadTbl = prev or fcCurReadTbl
	elseif k == ExprIfElse then
		local d2 = fcNodes[nodeId + 1]
		local ct, cv = fcAnalyzeExpr(d.y)
		local cl = d2.y
		if fcExpIf and cl ~= 0 and fcVOwn[cl] ~= nil and not fcVWrt[cl] and fcVInit[cl] ~= 0 then
			fcBindLocal(cl, ct, cv)
		end
		local tt, tv = fcAnalyzeExpr(d.z)
		local ft, fv = fcAnalyzeExpr(d2.x)
		if ct ~= CT_Unk then
			local useT = isTruthfulVal(ct, cv)
			return if useT then tt else ft, if useT then tv else fv
		end
	elseif k == ExprInterpString then
		local sList, eList = d.y, d.z
		local sc, ec = fcLists[sList], fcLists[eList]
		local onlyConst = sc == ec + 1
		for i = 1, ec do
			onlyConst = (fcAnalyzeExpr(fcLists[eList + i]) == CT_Str) and onlyConst
		end
		if onlyConst then
			local len = 0
			for i = 1, sc do
				len += #fcStrings[fcLists[sList + i]]
			end
			for i = 1, ec do
				len += #(fcCV[fcLists[eList + i]] :: string)
			end
			if len <= 4096 then
				if len == 0 then
					return CT_Str, ""
				elseif ec == 0 then
					return CT_Str, fcStrings[fcLists[sList + 1]]
				end
				local parts = table.create(sc + ec)
				for i = 1, ec do
					parts[i * 2 - 1] = fcStrings[fcLists[sList + i]]
					parts[i * 2] = fcCV[fcLists[eList + i]] :: string
				end
				parts[ec * 2 + 1] = fcStrings[fcLists[sList + sc]]
				return CT_Str, table.concat(parts)
			end
		end
	elseif k == ExprError then
		return CT_Unk, nil
	end
	return CT_Unk, nil
end

function fcAnalyzeExpr(nodeId: number): (number, any)
	if nodeId == 0 then
		return CT_Unk, nil
	end
	local d = fcNodes[nodeId]
	if not d then
		return CT_Unk, nil
	end
	local k = d.x
	local rt: number, rv: any
	if k <= ExprVarargs then
		if k == ExprLocal then
			local lid = d.y
			local lt = fcLocT[lid]
			if lt ~= nil and lt ~= CT_Unk then
				rt, rv = lt, fcLocV[lid]
			elseif fcTblDirty and fcTableLocals[lid] ~= nil then
				fcCurReadTbl = true
				return CT_Tbl, fcTableLocals[lid]
			else
				fcClearExpr(nodeId)
				return CT_Unk, nil
			end
		elseif k == ExprConstantNumber then
			rt, rv = CT_Num, fcNumbers[d.y]
		elseif k == ExprConstantString then
			rt, rv = CT_Str, fcStrings[d.y]
		elseif k == ExprConstantBool then
			rt, rv = CT_Bool, d.y ~= 0
		elseif k == ExprConstantNil then
			rt, rv = CT_Nil, false
		elseif k == ExprGroup then
			rt, rv = fcAnalyzeExpr(d.y)
		else
			fcClearExpr(nodeId)
			return CT_Unk, nil
		end
	elseif k == ExprTypeAssertion or k == ExprInstantiate then
		rt, rv = fcAnalyzeExpr(d.y)
	else
		rt, rv = fcComputeExpr(nodeId, k, d)
	end
	if rt == CT_Tbl then
		if fcRecFix then
			fcClearExpr(nodeId)
		end
	elseif rt == CT_Unk then
		fcClearExpr(nodeId)
	elseif fcDirectWrite then
		fcCT[nodeId], fcCV[nodeId] = rt, rv
	else
		recordConstVal(fcCT, fcCV, fcECh, nodeId, rt, rv)
	end
	return rt, rv
end

function fcVisitStat(nodeId: number)
	if nodeId == 0 then
		return
	end
	local d = fcNodes[nodeId]
	if not d then
		return
	end
	local k = d.x
	if k == StatBreak or k == StatContinue or k == StatTypeAlias then
		return
	end
	if k == StatBlock then
		local bl = d.y
		local bc = fcLists[bl]
		for i = bl + 1, bl + bc do
			fcVisitStat(fcLists[i])
		end
	elseif k == StatLocal then
		local vList, eList = d.y, d.z
		local vc, ec = fcLists[vList], fcLists[eList]
		local mn = if vc < ec then vc else ec
		for i = 1, mn do
			local vid = fcLists[vList + i]
			local ct, cv = fcAnalyzeExpr(fcLists[eList + i])
			if fcVOwn[vid] ~= nil and not fcVWrt[vid] then
				fcBindLocal(vid, ct, cv)
			end
		end
		if vc > ec then
			local lk = if ec > 0 then fcNodes[fcLists[eList + ec]].x else 0
			if ec == 0 or (lk ~= ExprCall and lk ~= ExprMethodCall and lk ~= ExprTableCall and lk ~= ExprVarargs) then
				for i = ec + 1, vc do
					local vid = fcLists[vList + i]
					if fcVOwn[vid] ~= nil and not fcVWrt[vid] then
						fcRecLocal(vid, CT_Nil, false, true)
					end
				end
			end
		else
			for i = vc + 1, ec do
				fcAnalyzeExpr(fcLists[eList + i])
			end
		end
	elseif k == StatIf then
		local d2 = fcNodes[nodeId + 1]
		local ct, cv = fcAnalyzeExpr(d.y)
		local cl = d2.y
		if fcExpIf and cl ~= 0 and fcVOwn[cl] ~= nil and not fcVWrt[cl] and fcVInit[cl] ~= 0 then
			fcBindLocal(cl, ct, cv)
		end
		fcVisitStat(d.z)
		if d2.x ~= 0 then
			fcVisitStat(d2.x)
		end
	elseif k == StatAssign then
		fcVisitList(d.y)
		fcVisitList(d.z)
	elseif k == StatReturn then
		fcVisitList(d.y)
	elseif k == StatExpr then
		fcAnalyzeExpr(d.y)
	elseif k == StatLocalFunction then
		fcAnalyzeExpr(d.z)
	else
		walkChildren(fcTree, nodeId, k, fcAnalyzeExpr, fcVisitStat)
	end
end

local function foldConstants(ctx: any, rootId: number, eCh: ChangeStack?, lCh: ChangeStack?, fnReadTbl: any?)
	fcActive = true
	local tree: CompileTree = ctx.tree
	fcTree, fcNodes, fcLists, fcStrings, fcNumbers = tree, tree.nodes, tree.lists, tree.strings, tree.numbers
	local vars = ctx.vars
	fcCT, fcCV, fcLocT, fcLocV = ctx.constTypes, ctx.constVals, ctx.locstantTypes, ctx.locstantVals
	fcVOwn, fcVWrt, fcVInit, fcVConst = vars.owner, vars.written, vars.init, vars.constant
	fcBiMap, fcFoldLibK, fcVecDbl = ctx.builtinsFold, ctx.builtinsFoldLibraryK, ctx.vectorPrecision == 1
	fcCb = ctx.opts.libraryMemberConstantCb
	local fl = ctx.flags
	fcTblConsts, fcGlobals = ctx.tableConstants, ctx.globals
	fcRecFix, fcExpIf = fl.LuauCompileConstantRecordFix == true, fl.LuauExperimentalIfLocalSyntax == true
	fcECh, fcLCh, fcFnReadTbl = eCh, lCh, fnReadTbl
	fcWasEmpty = eCh == nil and not ctx.foldedOnce
	ctx.foldedOnce = true
	fcDirectWrite = fcWasEmpty and eCh == nil
	local tableLocals = ctx.fcTableLocals
	if tableLocals == nil then
		tableLocals = {}
		ctx.fcTableLocals = tableLocals
	end
	local biTypes = ctx.fcBiTypes
	if biTypes == nil then
		biTypes = {}
		ctx.fcBiTypes = biTypes
	end
	local biVals = ctx.fcBiVals
	if biVals == nil then
		biVals = {}
		ctx.fcBiVals = biVals
	end
	fcTableLocals, fcBiTypes, fcBiVals = tableLocals, biTypes, biVals
	fcTblDirty, fcCurReadTbl, fcUsedBi, fcBiTop = false, false, false, 0

	fcVisitStat(rootId)
	if fcTblDirty then
		table.clear(tableLocals)
		fcTblDirty = false
	end
	if fcUsedBi then
		table.clear(biVals)
		fcUsedBi = false
	end
	clearFcRefs()
	fcActive = false
end

local function clearFoldState()
	if fcActive then
		if fcTblDirty and fcTableLocals ~= nil then
			table.clear(fcTableLocals)
			fcTblDirty = false
		end
		if fcUsedBi and fcBiVals ~= nil then
			table.clear(fcBiVals)
			fcUsedBi = false
		end
		clearFcRefs()
		fcActive = false
	end
	if tvActive then
		clearTvRefs()
	end
end

return table.freeze({
	TableConstantKind = TableConstantKind,
	TERM_K = TERM_K,
	createVariables = createVariables,
	clearVariables = clearVariables,
	createChangeStack = createChangeStack,
	isTruthfulVal = isTruthfulVal,
	isConstantTrue = isConstantTrue,
	isConstantFalse = isConstantFalse,
	alwaysTerminates = alwaysTerminates,
	unwrapExprOfType = unwrapExprOfType,
	assignMutable = assignMutable,
	trackValuesAndAnalyzeO1 = trackValuesAndAnalyzeO1,
	undoChanges = undoChanges,
	foldConstants = foldConstants,
	clearFoldState = clearFoldState,
})
