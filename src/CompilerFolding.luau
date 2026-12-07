--!strict
--!optimize 2
--!native
-- Luau 0.749 ValueTracking, ConstantFolding, TableShape, and Utils port.
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local Arena = require("./Arena")
local CompilerBuiltinFolding = require("./CompilerBuiltinFolding")
local CompilerBuiltins = require("./CompilerBuiltins")

local K, CT, GlobalState = Arena.Kinds, CompilerBuiltins.ConstantType, CompilerBuiltins.GlobalState
local roundf, analyzeCallBuiltin, walkChildren =
	CompilerBuiltins.roundf, CompilerBuiltins.analyzeCallBuiltin, CompilerBuiltins.walkChildren
local CT_Unk, CT_Nil, CT_Bool, CT_Num = CT.Unknown, CT.Nil, CT.Boolean, CT.Number
local CT_Vecf, CT_Vecd, CT_Str, CT_Tbl = CT.Vectorf, CT.Vectord, CT.String, CT.Table
local K_Loc, K_Num, K_Str, K_Bool =
	K.AstExprLocal, K.AstExprConstantNumber, K.AstExprConstantString, K.AstExprConstantBool
local K_Grp, K_Var, K_Bin, K_IdxN = K.AstExprGroup, K.AstExprVarargs, K.AstExprBinary, K.AstExprIndexName
local K_Call, K_IdxE, K_Tbl, K_Blk = K.AstExprCall, K.AstExprIndexExpr, K.AstExprTable, K.AstStatBlock
local K_SLoc, K_SIf, K_Ret, K_Brk = K.AstStatLocal, K.AstStatIf, K.AstStatReturn, K.AstStatBreak
local K_Cont, K_Glb, K_TA, K_Inst = K.AstStatContinue, K.AstExprGlobal, K.AstExprTypeAssertion, K.AstExprInstantiate
local NON_ESC_OP: { [string]: boolean } = {}
for op in string.gmatch("CompareLt CompareLe CompareGt CompareGe CompareEq CompareNe And Or", "%S+") do
	NON_ESC_OP[op] = true
end
table.freeze(NON_ESC_OP)
local EMPTY_TYPES: { [string]: number }, EMPTY_VALS: { [string]: any } =
	table.freeze({}) :: any, table.freeze({}) :: any
local VEC_COMP: { [string]: number } =
	table.freeze({ x = 1, X = 1, y = 2, Y = 2, z = 3, Z = 3 } :: { [string]: number })
local TERM_K: { [number]: boolean } =
	table.freeze({ [K_Ret] = true, [K_Brk] = true, [K_Cont] = true, [K_Blk] = true, [K_SIf] = true })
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
local function clearVariables(v: VariableTable)
	table.clear(v.init)
	table.clear(v.owner)
	table.clear(v.lastUsed)
	table.clear(v.written)
	table.clear(v.constant)
	table.clear(v.nonLexicalUse)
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
local function alwaysTerminates(arena: Arena.ArenaImpl, ct: any, cv: any, id: number, cache: any?): boolean
	if id == 0 then
		return false
	end
	local k = arena.kinds[id]
	if k == K_Ret or k == K_Brk or k == K_Cont then
		return true
	elseif k ~= K_Blk and k ~= K_SIf then
		return false
	elseif cache and cache[id] ~= nil then
		return cache[id]
	end
	local node, res = arena.nodes[id], false
	if not node then
		return false
	elseif k == K_Blk then
		if node.body ~= 0 then
			local lv, kinds = arena.listValues, arena.kinds
			for i = arena.listFirsts[node.body], arena.listFirsts[node.body] + arena.listCounts[node.body] - 1 do
				local sid = lv[i]
				if TERM_K[kinds[sid]] and alwaysTerminates(arena, ct, cv, sid, cache) then
					res = true
					break
				end
			end
		end
	elseif isConstantTrue(ct, cv, node.condition) then
		res = alwaysTerminates(arena, ct, cv, node.thenbody, cache)
	elseif node.elsebody ~= 0 then
		local tOk = isConstantFalse(ct, cv, node.condition) or alwaysTerminates(arena, ct, cv, node.thenbody, cache)
		res = tOk and alwaysTerminates(arena, ct, cv, node.elsebody, cache)
	end
	if cache then
		cache[id] = res
	end
	return res
end
local function unwrapExprOfType(arena: Arena.ArenaImpl, cur: number, targetKind: number): number
	local kinds, nodes = arena.kinds, arena.nodes
	while cur ~= 0 do
		local k = kinds[cur]
		if k == targetKind then
			return cur
		elseif k == K_Grp or k == K_TA then
			cur = nodes[cur].expr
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

local function trackValuesAndAnalyzeO1(ctx: any, doO1: boolean): ({ number }, boolean)
	local arena, nodes, kinds, lf = ctx.arena, ctx.nodes, ctx.kinds, ctx.listFirsts
	local lc, lv, bindings, symbols = ctx.listCounts, ctx.listValues, ctx.bindings, ctx.symbols
	local globals, vars, fl = ctx.globals, ctx.vars, ctx.flags
	local vInit, vOwn, vWrt, vLast, vNonLex = vars.init, vars.owner, vars.written, vars.lastUsed, vars.nonLexicalUse
	local trackEx, checkEx = fl.LuauOptimizeExportTable == true, fl.LuauExportValueSyntax == true
	local exFuncs = if trackEx then ctx.exports.exportedFunctions else nil
	local exVars = if trackEx then ctx.exports.exportedVariables else nil
	local fIf, fWh = fl.LuauExperimentalIfLocalSyntax == true, fl.LuauExperimentalWhileLocalSyntax == true
	local fTblFix, fTblCond = fl.LuauCompileTableFoldFix == true, fl.LuauCompileTableFoldConditionLocals == true
	local getfenvSym, setfenvSym = ctx.symbolByName["getfenv"], ctx.symbolByName["setfenv"]
	local builtins, tblConsts, shapes = ctx.builtins, ctx.tableConstants, ctx.tableShapes
	local tables: { [number]: number }, fields: { [number]: { [number]: boolean } } = table.create(#bindings) :: any, {}
	local loops: { [number]: number }, tblCands: { number }, foundCalls: { number } =
		table.create(#bindings) :: any, {}, {}
	local functions: { number }, funcHasCalls: { [number]: boolean } = {}, {}
	local curBlock, curHasCalls, hasNative, getfenvUsed = 0, false, false, false
	local setfenvUsed, hasTypeAliases, hasClasses = false, false, false
	local biCtx: any = if doO1
		then { arena = arena, globals = globals, variables = vars, options = ctx.opts, flags = fl }
		else nil
	if biCtx ~= nil then
		biCtx.kinds, biCtx.listFirsts, biCtx.listCounts, biCtx.listValues = kinds, lf, lc, lv
		biCtx.builtins, biCtx.disabledById = builtins, false
	end

	local function span(id: number): (number, number)
		return if id ~= 0 then lf[id] else 0, if id ~= 0 then lc[id] else 0
	end
	local function getShape(target: number): TableShapePrediction
		local sh = shapes[target] or { arraySize = 0, hashSize = 0 }
		shapes[target] = sh
		return sh
	end
	local function trackShapeAssign(veId: number)
		local vk = kinds[veId]
		if vk ~= K_IdxN and vk ~= K_IdxE then
			return
		end
		local ve = nodes[veId]
		local target = if kinds[ve.expr] == K_Loc then tables[nodes[ve.expr]["local"]] else nil
		if not target then
			return
		elseif vk == K_IdxN then
			local tf = fields[target] or {}
			fields[target] = tf
			if not tf[ve.index] then
				tf[ve.index] = true
				getShape(target).hashSize += 1
			end
		else
			local idxId, sh = ve.index, getShape(target)
			local ik = kinds[idxId]
			if ik == K_Num and nodes[idxId].value == sh.arraySize + 1 then
				sh.arraySize += 1
			elseif ik == K_Loc and sh.arraySize == 0 and loops[nodes[idxId]["local"]] then
				sh.arraySize = loops[nodes[idxId]["local"]]
			end
		end
	end
	local function pushL(varId: number, initId: number, ownerId: number)
		vInit[varId], vOwn[varId], vLast[varId] = initId, ownerId, 0
	end
	local function writeVar(cur: number)
		while cur ~= 0 do
			local k = kinds[cur]
			if k == K_Loc then
				local node = nodes[cur]
				local lid = node["local"]
				if vOwn[lid] == nil then
					vOwn[lid], vInit[lid] = 0, 0
				end
				vWrt[lid], vLast[lid] = true, cur
				vNonLex[lid] = vNonLex[lid] or node.upvalue or bindings[lid].isExported
				return
			elseif k == K_Glb then
				globals[nodes[cur].name] = GlobalState.Written
				return
			elseif k == K_Grp or k == K_TA or k == K_Inst then
				cur = nodes[cur].expr
			else
				return
			end
		end
	end
	local function markEsc(eid: number)
		while eid ~= 0 do
			local k = kinds[eid]
			if k == K_Loc then
				tblConsts[nodes[eid]["local"]] = 0
				return
			elseif k == K_Grp or k == K_TA or k == K_Inst then
				eid = nodes[eid].expr
			elseif k == K.AstExprIfElse then
				markEsc(nodes[eid].trueExpr)
				eid = nodes[eid].falseExpr
			elseif k == K_Bin and (nodes[eid].op == "And" or nodes[eid].op == "Or") then
				markEsc(nodes[eid].left)
				eid = nodes[eid].right
			else
				return
			end
		end
	end
	local function markEscList(listId: number, maxC: number?)
		if listId ~= 0 then
			local n = lc[listId]
			local cnt = if maxC and maxC < n then maxC else n
			for i = lf[listId], lf[listId] + cnt - 1 do
				markEsc(lv[i])
			end
		end
	end
	local function markEscIdx(eid: number, isLval: boolean)
		local k = kinds[eid]
		if k == K_IdxN or k == K_IdxE then
			markEsc(nodes[eid].expr)
			if k == K_IdxE and not fTblFix and isLval then
				markEsc(nodes[eid].index)
			end
		end
	end
	local function writeTarget(eid: number, shape: boolean)
		writeVar(eid)
		if doO1 then
			if shape then
				trackShapeAssign(eid)
			end
			markEscIdx(eid, true)
		end
	end

	local visitStat: (number) -> ()
	local visitExpr: (number) -> ()
	local function visitList(listId: number)
		if listId ~= 0 then
			for i = lf[listId], lf[listId] + lc[listId] - 1 do
				visitExpr(lv[i])
			end
		end
	end
	local function visitCondLocal(node: any, flag: boolean, initId: number)
		if node.conditionLocal and node.conditionLocal ~= 0 then
			if flag then
				pushL(node.conditionLocal, initId, 0)
			end
			if doO1 and fTblCond then
				markEsc(node.condition)
			end
		end
	end

	function visitExpr(nodeId: number)
		if nodeId == 0 then
			return
		end
		local k = kinds[nodeId]
		while k == K_IdxN do
			nodeId = nodes[nodeId].expr
			k = if nodeId ~= 0 then kinds[nodeId] else nil
		end
		if k == nil or (k >= K.AstExprConstantNil and k <= K_Str) then
			return
		end
		local node = nodes[nodeId]
		if k == K_Loc then
			local lid = node["local"]
			if vOwn[lid] == nil then
				vOwn[lid], vInit[lid] = 0, 0
			end
			vLast[lid] = nodeId
			vNonLex[lid] = vNonLex[lid] or node.upvalue or (checkEx and bindings[lid].isExported)
		elseif k == K_Bin then
			if doO1 and fTblFix and not NON_ESC_OP[node.op] then
				markEsc(node.left)
				markEsc(node.right)
			end
			visitExpr(node.left)
			visitExpr(node.right)
		elseif k == K_Call then
			curHasCalls = true
			if doO1 then
				markEscList(node.args)
				if node.self then
					markEscIdx(node.func, false)
				end
			end
			visitExpr(node.func)
			visitList(node.args)
			if doO1 and not node.self then
				analyzeCallBuiltin(biCtx, nodeId, node)
				if builtins[nodeId] then
					foundCalls[#foundCalls + 1] = nodeId
				end
			end
		elseif k == K_IdxE then
			if doO1 and fTblFix then
				markEsc(node.index)
			end
			visitExpr(node.expr)
			visitExpr(node.index)
		elseif k == K_Glb then
			getfenvUsed = getfenvUsed or node.name == getfenvSym
			setfenvUsed = setfenvUsed or node.name == setfenvSym
		elseif k == K_Tbl then
			if node.items ~= 0 then
				for i = lf[node.items], lf[node.items] + lc[node.items] - 1 do
					local it = lv[i]
					if doO1 then
						if it.key ~= 0 then
							markEsc(it.key)
						end
						markEsc(it.value)
					end
					if it.key ~= 0 then
						visitExpr(it.key)
					end
					visitExpr(it.value)
				end
			end
		elseif k == K_Grp or k == K_TA or k == K_Inst or k == K.AstExprUnary then
			visitExpr(node.expr)
		elseif k == K.AstExprFunction then
			local prev = curHasCalls
			curHasCalls = false
			if node.self and node.self ~= 0 then
				pushL(node.self, 0, 0)
			end
			if node.args ~= 0 then
				for i = lf[node.args], lf[node.args] + lc[node.args] - 1 do
					pushL(lv[i], 0, 0)
				end
			end
			visitStat(node.body)
			functions[#functions + 1] = nodeId
			funcHasCalls[nodeId], curHasCalls = curHasCalls, prev or curHasCalls
			hasNative = hasNative
				or (node.attributes ~= 0 and Arena.listHasProp(arena, node.attributes, "type", "Native"))
		elseif k == K.AstExprIfElse then
			visitExpr(node.condition)
			visitCondLocal(node, fIf, node.condition)
			visitExpr(node.trueExpr)
			visitExpr(node.falseExpr)
		elseif k == K.AstExprInterpString or k == K.AstExprError then
			visitList(node.expressions)
		end
	end

	function visitStat(nodeId: number)
		if nodeId == 0 then
			return
		end
		local k = kinds[nodeId]
		if k == nil or k == K_Brk or k == K_Cont then
			return
		elseif k == K.AstStatTypeAlias then
			hasTypeAliases = true
			return
		end
		local node = nodes[nodeId]
		if k == K_Blk then
			local old = curBlock
			curBlock = nodeId
			if node.body ~= 0 then
				for i = lf[node.body], lf[node.body] + lc[node.body] - 1 do
					visitStat(lv[i])
				end
			end
			curBlock = old
		elseif k == K_SLoc then
			local vf, vc = span(node.vars)
			local ef, ec = span(node.values)
			if doO1 and vc == 1 and ec == 1 then
				local valId, tblId = lv[ef], 0
				local vk = kinds[valId]
				if vk == K_Tbl then
					tblId = valId
				elseif vk == K_Call then
					local vn = nodes[valId]
					local isSmt = not vn.self and vn.args ~= 0 and lc[vn.args] == 2 and kinds[vn.func] == K_Glb
					if isSmt and symbols[nodes[vn.func].name] == "setmetatable" and kinds[lv[lf[vn.args]]] == K_Tbl then
						tblId = lv[lf[vn.args]]
					end
				end
				if tblId ~= 0 and (nodes[tblId].items == 0 or lc[nodes[tblId].items] == 0) then
					tables[lv[vf]] = tblId
				end
			end
			if doO1 and math.min(vc, ec) > 0 then
				markEscList(node.values, math.min(vc, ec))
			end
			visitList(node.values)
			for i = 0, vc - 1 do
				local vid, initId = lv[vf + i], if i < ec then lv[ef + i] else 0
				pushL(vid, initId, curBlock)
				if trackEx and exVars ~= nil and bindings[vid].isExported then
					exVars[#exVars + 1] = vid
				end
				if doO1 and initId ~= 0 and not vWrt[vid] and tblConsts[vid] == nil then
					if unwrapExprOfType(arena, initId, K_Tbl) ~= 0 then
						tblCands[#tblCands + 1] = vid
					end
				end
			end
		elseif k == K_SIf then
			visitExpr(node.condition)
			visitCondLocal(node, fIf, node.condition)
			visitStat(node.thenbody)
			visitStat(node.elsebody)
		elseif k == K.AstStatExpr then
			visitExpr(node.expr)
		elseif k == K_Ret then
			if doO1 then
				markEscList(node.list)
			end
			visitList(node.list)
		elseif k == K.AstStatAssign then
			if node.vars ~= 0 then
				for i = lf[node.vars], lf[node.vars] + lc[node.vars] - 1 do
					local ve = lv[i]
					writeTarget(ve, true)
					visitExpr(ve)
				end
			end
			if doO1 then
				markEscList(node.values)
			end
			visitList(node.values)
		elseif k == K.AstStatCompoundAssign then
			writeTarget(node.var, false)
			if doO1 and fTblFix and not NON_ESC_OP[node.op] then
				markEsc(node.var)
				markEsc(node.value)
			end
			visitExpr(node.var)
			visitExpr(node.value)
		elseif k == K.AstStatFor then
			pushL(node.var, 0, 0)
			if doO1 and node.step == 0 and kinds[node.from] == K_Num and kinds[node.to] == K_Num then
				local tv = nodes[node.to].value
				loops[node.var] = if nodes[node.from].value == 1.0
						and tv >= 1.0
						and tv <= 16.0
					then math.floor(tv)
					else loops[node.var]
			end
			walkChildren(arena, k, node, visitExpr, visitStat)
		elseif k == K.AstStatForIn then
			if node.vars ~= 0 then
				for i = lf[node.vars], lf[node.vars] + lc[node.vars] - 1 do
					pushL(lv[i], 0, 0)
				end
			end
			if doO1 then
				markEscList(node.values)
			end
			walkChildren(arena, k, node, visitExpr, visitStat)
		elseif k == K.AstStatWhile then
			visitExpr(node.condition)
			visitCondLocal(node, fWh, 0)
			visitStat(node.body)
		elseif k == K.AstStatFunction then
			writeTarget(node.name, true)
			walkChildren(arena, k, node, visitExpr, visitStat)
		elseif k == K.AstStatLocalFunction then
			pushL(node.name, node.func, curBlock)
			if bindings[node.name].isExported then
				vNonLex[node.name] = true
				if trackEx and exFuncs then
					exFuncs[node.name] = true
					if exVars then
						exVars[#exVars + 1] = node.name
					end
				end
			end
			visitExpr(node.func)
		else
			if k == K.AstStatClass then
				hasClasses = true
				if node.declModifier == "None" then
					writeTarget(node.exprName, false)
					visitExpr(node.exprName)
				end
			end
			walkChildren(arena, k, node, visitExpr, visitStat)
		end
	end

	visitStat(ctx.rootId)
	if doO1 then
		for _, lid in tblCands do
			tblConsts[lid] = if vOwn[lid] ~= nil
					and not vWrt[lid]
					and tblConsts[lid] == nil
				then TableConstantKind.ConstantTable
				else tblConsts[lid]
		end
		if #foundCalls > 0 then
			local disList = ctx.opts.disabledBuiltins
			local disSet = if disList
				then CompilerBuiltins.buildDisabledSet(disList, arena, globals, ctx.opts, fl)
				else nil
			local anyBi = false
			for _, callId in foundCalls do
				local bObj, bMeth = CompilerBuiltins.getBuiltin(nodes[callId].func, arena, globals, vars)
				if
					not bMeth or (disSet and CompilerBuiltins.isBuiltinDisabled(disSet, bObj, bMeth, builtins[callId]))
				then
					builtins[callId] = nil
				else
					anyBi = true
				end
			end
			ctx.hasBuiltins = anyBi
		end
		ctx.getfenvUsed, ctx.setfenvUsed = getfenvUsed, setfenvUsed
	end
	ctx.hasTypeAliases, ctx.hasClasses, ctx.funcHasCalls = hasTypeAliases, hasClasses, funcHasCalls
	return functions, hasNative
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
local function foldUnaryVal(op: string, at: number, av: any): (number, any)
	assert(at ~= CT_Unk, "expected known constant")
	if op == "Not" then
		return CT_Bool, not isTruthfulVal(at, av)
	elseif op == "Minus" then
		if at == CT_Num then
			return CT_Num, -(av :: number)
		elseif at == CT_Vecf or at == CT_Vecd then
			local v = av :: { number }
			local res = if at == CT_Vecf
				then { roundf(-v[1]), roundf(-v[2]), roundf(-v[3]), roundf(-v[4]) }
				else { -v[1], -v[2], -v[3], -v[4] }
			return at, res
		end
	elseif op == "Len" and at == CT_Str then
		return CT_Num, #(av :: string)
	end
	return CT_Unk, nil
end
local function evalVecComp(op: string, dbl: boolean, a: number, b: number): number
	if op == "Add" then
		return a + b
	elseif op == "Sub" then
		return a - b
	elseif op == "Mul" then
		return a * b
	elseif op == "Div" then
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
local function foldBinaryVec(op: string, dbl: boolean, lt: number, lv: any, rt: number, rv: any): (number, any)
	local vt, isAS = if dbl then CT_Vecd else CT_Vecf, op == "Add" or op == "Sub"
	local lvec: { number }?, rvec: { number }? = if lt == vt then lv else nil, if rt == vt then rv else nil
	local bothV = lvec ~= nil and rvec ~= nil
	if (isAS and not bothV) or (not bothV and not ((lvec and rt == CT_Num) or (rvec and lt == CT_Num))) then
		return CT_Unk, nil
	end
	local l1, l2, l3, l4 = vecExpand(lvec, lv, dbl)
	local r1, r2, r3, r4 = vecExpand(rvec, rv, dbl)
	local w = evalVecComp(op, dbl, l4, r4)
	w = if dbl then w else roundf(w)
	if not isAS and w ~= 0.0 and not ((lvec ~= nil and l4 ~= 0.0) or (rvec ~= nil and r4 ~= 0.0)) then
		return CT_Unk, nil
	end
	local x, y, z = evalVecComp(op, dbl, l1, r1), evalVecComp(op, dbl, l2, r2), evalVecComp(op, dbl, l3, r3)
	return vt, if dbl then { x, y, z, w } else { roundf(x), roundf(y), roundf(z), w }
end
local function foldBinaryVal(op: string, lt: number, lv: any, rt: number, rv: any): (number, any)
	assert(lt ~= CT_Unk, "expected known lhs constant")
	if op == "Add" or op == "Sub" or op == "Mul" or op == "Div" or op == "FloorDiv" then
		if lt == CT_Num and rt == CT_Num then
			local l, r = lv :: number, rv :: number
			return CT_Num,
				if op == "Add"
					then l + r
					elseif op == "Sub" then l - r
					elseif op == "Mul" then l * r
					elseif op == "Div" then l / r
					else math.floor(l / r)
		elseif lt == CT_Vecf or rt == CT_Vecf or lt == CT_Vecd or rt == CT_Vecd then
			return foldBinaryVec(op, lt == CT_Vecd or rt == CT_Vecd, lt, lv, rt, rv)
		end
	elseif (op == "Mod" or op == "Pow") and lt == CT_Num and rt == CT_Num then
		return CT_Num, if op == "Mod" then (lv :: number) % (rv :: number) else (lv :: number) ^ (rv :: number)
	elseif op == "Concat" and lt == CT_Str and rt == CT_Str and #(lv :: string) + #(rv :: string) <= 4096 then
		return CT_Str, (lv :: string) .. (rv :: string)
	elseif op == "CompareNe" or op == "CompareEq" then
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
		return CT_Bool, if op == "CompareEq" then eq else not eq
	elseif
		(op == "CompareLt" or op == "CompareLe" or op == "CompareGt" or op == "CompareGe")
		and lt == CT_Num
		and rt == CT_Num
	then
		local l, r = lv :: number, rv :: number
		return CT_Bool,
			if op == "CompareLt"
				then l < r
				elseif op == "CompareLe" then l <= r
				elseif op == "CompareGt" then l > r
				else l >= r
	elseif op == "And" or op == "Or" then
		local useL = isTruthfulVal(lt, lv) == (op == "Or")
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

local function foldConstants(ctx: any, rootId: number, eCh: ChangeStack?, lCh: ChangeStack?, fnReadTbl: any?)
	local arena, nodes, kinds, lf, lc, lv, symbols =
		ctx.arena, ctx.nodes, ctx.kinds, ctx.listFirsts, ctx.listCounts, ctx.listValues, ctx.symbols
	local cT, cV, vars, locT, locV = ctx.constTypes, ctx.constVals, ctx.vars, ctx.locstantTypes, ctx.locstantVals
	local vOwn, vWrt, vInit, vConst = vars.owner, vars.written, vars.init, vars.constant
	local biMap, foldLibK, vecDbl = ctx.builtinsFold, ctx.builtinsFoldLibraryK, ctx.vectorPrecision == 1
	local cb: ((string, string) -> any)? = ctx.opts.libraryMemberConstantCb
	local tblConsts, fl, globals = ctx.tableConstants, ctx.flags, ctx.globals
	local fRecFix, fExpIf = fl.LuauCompileConstantRecordFix == true, fl.LuauExperimentalIfLocalSyntax == true
	local wasEmpty = eCh == nil and not ctx.foldedOnce
	ctx.foldedOnce = true
	local directWrite = wasEmpty and eCh == nil
	local tableLocals: { [number]: TableConstVal }, tblDirty, curReadTbl = {}, false, false
	local biTypes: { number }, biVals: { any }, biTop = {}, {}, 0

	local function span(id: number): (number, number)
		return if id ~= 0 then lf[id] else 0, if id ~= 0 then lc[id] else 0
	end
	local function recLocal(varId: number, ct: number, cv: any, newConst: boolean)
		local wasConst = vConst[varId] == true
		vConst[varId] = newConst
		if not newConst and ct == CT_Unk and wasEmpty then
			return
		end
		local pt = locT[varId]
		local hadPrev = pt ~= nil and pt ~= CT_Unk
		local pv = if hadPrev then locV[varId] else nil
		local changed = if not hadPrev then ct ~= CT_Unk else not constIdent(pt, pv, ct, cv)
		if changed or wasConst ~= newConst then
			if lCh then
				pushChange(lCh, varId, if hadPrev then pt else CT_Unk, pv, wasConst)
			end
			if changed then
				locT[varId], locV[varId] = ct, cv
			end
		end
	end
	local function bindLocal(varId: number, ct: number, cv: any)
		if ct == CT_Tbl then
			recLocal(varId, CT_Unk, nil, false)
			if tblConsts[varId] == TableConstantKind.ConstantTable then
				tableLocals[varId], tblDirty = cv :: TableConstVal, true
			end
		else
			recLocal(varId, ct, cv, ct ~= CT_Unk)
		end
	end
	local function clearExpr(nodeId: number)
		if not wasEmpty then
			local ot = cT[nodeId]
			if ot ~= nil and ot ~= CT_Unk then
				recordConstVal(cT, cV, eCh, nodeId, CT_Unk, nil)
			end
		end
	end

	local analyzeExpr: (number) -> (number, any)
	local visitStat: (number) -> ()
	local function visitList(listId: number)
		if listId ~= 0 then
			for i = lf[listId], lf[listId] + lc[listId] - 1 do
				analyzeExpr(lv[i])
			end
		end
	end
	local function computeExpr(nodeId: number, k: number, node: any): (number, any)
		if k == K_Bin then
			local lt, lv_ = analyzeExpr(node.left)
			local rt, rv = analyzeExpr(node.right)
			if lt ~= CT_Unk and (rt ~= CT_Unk or node.op == "And" or node.op == "Or") then
				return foldBinaryVal(node.op, lt, lv_, rt, rv)
			end
		elseif k == K_IdxN then
			local vt, vv = analyzeExpr(node.expr)
			local iname = symbols[node.index]
			if vt == CT_Unk then
				if foldLibK ~= nil and kinds[node.expr] == K_Glb then
					local gsym = nodes[node.expr].name
					if (if globals ~= nil then (globals[gsym] or 0) else 0) == 0 then
						local gname, rt: number, rv: any = symbols[gsym], CT_Unk, nil
						if gname == "math" and foldLibK[-1] then
							rt, rv = CompilerBuiltinFolding.foldBuiltinMathRaw(iname)
						end
						if rt == CT_Unk and cb and foldLibK[gsym] == true then
							rt, rv = CompilerBuiltins.fromCompileConstantRaw(cb(gname, iname), vecDbl)
						end
						return rt, rv
					end
				end
			elseif (vt == CT_Vecf or vt == CT_Vecd) and VEC_COMP[iname] then
				return CT_Num, (vv :: { number })[VEC_COMP[iname]]
			elseif vt == CT_Tbl and (vv :: TableConstVal).types[iname] ~= nil then
				return (vv :: TableConstVal).types[iname], (vv :: TableConstVal).vals[iname]
			end
		elseif k == K_Call then
			local bfid = if biMap then biMap[nodeId] else nil
			analyzeExpr(node.func)
			if bfid and bfid ~= 0 then
				local af, ac = span(node.args)
				local base, ok = biTop, true
				biTop = base + ac
				for i = 0, ac - 1 do
					local act, acv = analyzeExpr(lv[af + i])
					if act == CT_Unk or act == CT_Tbl then
						ok = false
					elseif ok then
						biTypes[base + i + 1], biVals[base + i + 1] = act, acv
					end
				end
				biTop = base
				if ok then
					return CompilerBuiltinFolding.foldBuiltinRaw(bfid, biTypes, biVals, ac, vecDbl, base)
				end
				return CT_Unk, nil
			end
			visitList(node.args)
		elseif k == K_IdxE then
			local vt, vv = analyzeExpr(node.expr)
			local it, iv = analyzeExpr(node.index)
			if vt == CT_Tbl and it == CT_Str and #(iv :: string) > 0 then
				local tv = vv :: TableConstVal
				if tv.types[iv :: string] ~= nil then
					return tv.types[iv :: string], tv.vals[iv :: string]
				end
			end
		elseif k == K_Tbl then
			local itemCount = if node.items == 0 then 0 else lc[node.items]
			if itemCount == 0 then
				return CT_Tbl, { types = EMPTY_TYPES, vals = EMPTY_VALS, fromLibrary = false }
			end
			local tmap: { [string]: number }?, vmap: { [string]: any }? = nil, nil
			local uniqueKeys, canBeConst = 0, true
			for i = lf[node.items], lf[node.items] + itemCount - 1 do
				local it = lv[i]
				local vt, vv = analyzeExpr(it.value)
				local kt: number, kv: any = CT_Unk, nil
				if it.key ~= 0 then
					kt, kv = analyzeExpr(it.key)
				end
				local okIt = canBeConst
					and it.key ~= 0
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
		elseif k == K.AstExprUnary then
			local at, av = analyzeExpr(node.expr)
			if at ~= CT_Unk then
				return foldUnaryVal(node.op, at, av)
			end
		elseif k == K.AstExprFunction then
			local prev = curReadTbl
			curReadTbl = false
			visitStat(node.body)
			if curReadTbl and fnReadTbl ~= nil then
				fnReadTbl[nodeId] = true
			end
			curReadTbl = prev or curReadTbl
		elseif k == K.AstExprIfElse then
			local ct, cv = analyzeExpr(node.condition)
			local cl = node.conditionLocal
			if fExpIf and cl and cl ~= 0 and vOwn[cl] ~= nil and not vWrt[cl] and vInit[cl] ~= 0 then
				bindLocal(cl, ct, cv)
			end
			local tt, tv = analyzeExpr(node.trueExpr)
			local ft, fv = analyzeExpr(node.falseExpr)
			if ct ~= CT_Unk then
				local useT = isTruthfulVal(ct, cv)
				return if useT then tt else ft, if useT then tv else fv
			end
		elseif k == K.AstExprInterpString then
			local ef, ec = span(node.expressions)
			local sf, sc = span(node.strings)
			local onlyConst = sc == ec + 1
			for i = 0, ec - 1 do
				onlyConst = (analyzeExpr(lv[ef + i]) == CT_Str) and onlyConst
			end
			if onlyConst then
				local len = 0
				for i = 0, sc - 1 do
					len += #(lv[sf + i] :: string)
				end
				for i = 0, ec - 1 do
					len += #(cV[lv[ef + i]] :: string)
				end
				if len <= 4096 then
					if len == 0 then
						return CT_Str, ""
					elseif ec == 0 then
						return CT_Str, lv[sf] :: string
					end
					local parts = table.create(sc + ec)
					for i = 0, ec - 1 do
						parts[i * 2 + 1], parts[i * 2 + 2] = lv[sf + i] :: string, cV[lv[ef + i]] :: string
					end
					parts[ec * 2 + 1] = lv[sf + ec] :: string
					return CT_Str, table.concat(parts)
				end
			end
		elseif k == K.AstExprError then
			visitList(node.expressions)
		end
		return CT_Unk, nil
	end
	function analyzeExpr(nodeId: number): (number, any)
		if nodeId == 0 then
			return CT_Unk, nil
		end
		local k = kinds[nodeId]
		if k == nil then
			return CT_Unk, nil
		end
		local rt: number, rv: any = CT_Unk, nil
		if k <= K_Var then
			if k == K_Loc then
				local lid = nodes[nodeId]["local"]
				local lt = locT[lid]
				if lt ~= nil and lt ~= CT_Unk then
					rt, rv = lt, locV[lid]
				elseif tblDirty and tableLocals[lid] ~= nil then
					curReadTbl = true
					return CT_Tbl, tableLocals[lid]
				else
					clearExpr(nodeId)
					return CT_Unk, nil
				end
			elseif k == K_Num then
				rt, rv = CT_Num, nodes[nodeId].value
			elseif k == K_Str then
				rt, rv = CT_Str, nodes[nodeId].value
			elseif k == K_Bool then
				rt, rv = CT_Bool, nodes[nodeId].value == true
			elseif k == K.AstExprConstantNil then
				rt, rv = CT_Nil, false
			elseif k == K_Grp then
				rt, rv = analyzeExpr(nodes[nodeId].expr)
			else
				clearExpr(nodeId)
				return CT_Unk, nil
			end
		elseif k == K_TA or k == K_Inst then
			rt, rv = analyzeExpr(nodes[nodeId].expr)
		else
			rt, rv = computeExpr(nodeId, k, nodes[nodeId])
		end
		if rt == CT_Tbl then
			if fRecFix then
				clearExpr(nodeId)
			end
		elseif rt == CT_Unk then
			clearExpr(nodeId)
		elseif directWrite then
			cT[nodeId], cV[nodeId] = rt, rv
		else
			recordConstVal(cT, cV, eCh, nodeId, rt, rv)
		end
		return rt, rv
	end
	function visitStat(nodeId: number)
		if nodeId == 0 then
			return
		end
		local k = kinds[nodeId]
		if k == nil or k == K_Brk or k == K_Cont or k == K.AstStatTypeAlias then
			return
		end
		local node = nodes[nodeId]
		if k == K_Blk then
			if node.body ~= 0 then
				for i = lf[node.body], lf[node.body] + lc[node.body] - 1 do
					visitStat(lv[i])
				end
			end
		elseif k == K_SLoc then
			local vf, vc = span(node.vars)
			local ef, ec = span(node.values)
			for i = 0, math.min(vc, ec) - 1 do
				local vid = lv[vf + i]
				local ct, cv = analyzeExpr(lv[ef + i])
				if vOwn[vid] ~= nil and not vWrt[vid] then
					bindLocal(vid, ct, cv)
				end
			end
			if vc > ec then
				local lk = if ec > 0 then kinds[lv[ef + ec - 1]] else 0
				if ec == 0 or (lk ~= K_Call and lk ~= K_Var) then
					for i = ec, vc - 1 do
						local vid = lv[vf + i]
						if vOwn[vid] ~= nil and not vWrt[vid] then
							recLocal(vid, CT_Nil, false, true)
						end
					end
				end
			else
				for i = vc, ec - 1 do
					analyzeExpr(lv[ef + i])
				end
			end
		elseif k == K_SIf then
			local ct, cv = analyzeExpr(node.condition)
			local cl = node.conditionLocal
			if fExpIf and cl and cl ~= 0 and vOwn[cl] ~= nil and not vWrt[cl] and vInit[cl] ~= 0 then
				bindLocal(cl, ct, cv)
			end
			visitStat(node.thenbody)
			visitStat(node.elsebody)
		elseif k == K.AstStatAssign or k == K_Ret then
			if k == K.AstStatAssign then
				visitList(node.vars)
			end
			visitList(node.values or node.list)
		elseif k == K.AstStatExpr or k == K.AstStatLocalFunction then
			analyzeExpr(node.expr or node.func)
		else
			walkChildren(arena, k, node, analyzeExpr, visitStat)
		end
	end

	visitStat(rootId)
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
})
