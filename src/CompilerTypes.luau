--!strict
--!optimize 2
--!native
-- Luau 0.749 Types and CostModel port.
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local Arena = require("./Arena")
local BytecodeDefs = require("./BytecodeDefs")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerFolding = require("./CompilerFolding")

local K, T, B = Arena.Kinds, BytecodeDefs.Types, BytecodeDefs.Builtins :: { [string]: number }
local CT, GS_DEFAULT = CompilerBuiltins.ConstantType, CompilerBuiltins.GlobalState.Default
local walkChildren, TERM_K = CompilerBuiltins.walkChildren, CompilerFolding.TERM_K
local TY_BOOL, TY_NUM, TY_STR, TY_VEC, TY_ANY =
	T.LBC_TYPE_BOOLEAN, T.LBC_TYPE_NUMBER, T.LBC_TYPE_STRING, T.LBC_TYPE_VECTOR, T.LBC_TYPE_ANY
local CT_Unk, CT_Nil, CT_Bool, CT_Num = CT.Unknown, CT.Nil, CT.Boolean, CT.Number
local K_Loc, K_Bin, K_IdxN, K_Call = K.AstExprLocal, K.AstExprBinary, K.AstExprIndexName, K.AstExprCall
local K_Blk, K_SLoc, K_SIf, K_Glb = K.AstStatBlock, K.AstStatLocal, K.AstStatIf, K.AstExprGlobal
local BI_BOOL, BI_NUM, BI_STR, BI_VEC = -1, -2, -4, -5
local BI_BC: { number } = table.freeze({ TY_BOOL, TY_NUM, TY_ANY, TY_STR, TY_VEC })
local PRIM: { [string]: number } = { ["nil"] = T.LBC_TYPE_NIL, boolean = TY_BOOL, number = TY_NUM, string = TY_STR }
PRIM.thread, PRIM.buffer, PRIM.vector, PRIM.any, PRIM.unknown =
	T.LBC_TYPE_THREAD, T.LBC_TYPE_BUFFER, TY_VEC, TY_ANY, TY_ANY
table.freeze(PRIM)
local SIMPLE_AST_TY: { [number]: number } =
	{ [K.AstTypeTable] = T.LBC_TYPE_TABLE, [K.AstTypeFunction] = T.LBC_TYPE_FUNCTION }
SIMPLE_AST_TY[K.AstTypeOptional], SIMPLE_AST_TY[K.AstTypeSingletonBool], SIMPLE_AST_TY[K.AstTypeSingletonString] =
	T.LBC_TYPE_NIL, TY_BOOL, TY_STR
table.freeze(SIMPLE_AST_TY)
local LIT_BI: { [number]: number } = { [K.AstExprConstantNumber] = BI_NUM, [K.AstExprConstantString] = BI_STR }
LIT_BI[K.AstExprConstantBool], LIT_BI[K.AstExprInterpString] = BI_BOOL, BI_STR
table.freeze(LIT_BI)
local CMP_OP: { [string]: boolean } = {}
for op in string.gmatch("CompareNe CompareEq CompareLt CompareLe CompareGt CompareGe", "%S+") do
	CMP_OP[op] = true
end
table.freeze(CMP_OP)
local BC_TO_BI: { [number]: number } =
	table.freeze({ [TY_BOOL] = BI_BOOL, [TY_NUM] = BI_NUM, [TY_STR] = BI_STR, [TY_VEC] = BI_VEC })
local BUILTIN_RET: { [number]: number } = {}
local S_BR_NUM =
	"MATH_ABS MATH_ACOS MATH_ASIN MATH_ATAN2 MATH_ATAN MATH_CEIL MATH_COSH MATH_COS MATH_DEG MATH_EXP MATH_FLOOR MATH_FMOD MATH_FREXP MATH_LDEXP MATH_LOG10 MATH_LOG MATH_MAX MATH_MIN MATH_MODF MATH_POW MATH_RAD MATH_SINH MATH_SIN MATH_SQRT MATH_TANH MATH_TAN BIT32_ARSHIFT BIT32_BAND BIT32_BNOT BIT32_BOR BIT32_BXOR BIT32_BTEST BIT32_EXTRACT BIT32_LROTATE BIT32_LSHIFT BIT32_REPLACE BIT32_RROTATE BIT32_RSHIFT STRING_BYTE STRING_LEN MATH_CLAMP MATH_SIGN MATH_ROUND BIT32_COUNTLZ BIT32_COUNTRZ RAWLEN BIT32_EXTRACTK TONUMBER BIT32_BYTESWAP BUFFER_READI8 BUFFER_READU8 BUFFER_READI16 BUFFER_READU16 BUFFER_READI32 BUFFER_READU32 BUFFER_READF32 BUFFER_READF64 VECTOR_MAGNITUDE VECTOR_DOT MATH_LERP"
local S_BR_VEC =
	"VECTOR VECTOR_NORMALIZE VECTOR_CROSS VECTOR_FLOOR VECTOR_CEIL VECTOR_ABS VECTOR_SIGN VECTOR_CLAMP VECTOR_MIN VECTOR_MAX VECTOR_LERP BUFFER_READVECTORF32X2 BUFFER_READVECTORF32X3 BUFFER_READVECTORF32X4"
local BI_GROUPS: { { any } } = {
	{ BI_NUM, S_BR_NUM },
	{ BI_STR, "TYPE STRING_CHAR TYPEOF STRING_SUB TOSTRING" },
	{ BI_BOOL, "MATH_ISNAN MATH_ISINF MATH_ISFINITE RAWEQUAL" },
	{ BI_VEC, S_BR_VEC },
}
for _, g in BI_GROUPS do
	for name in string.gmatch(g[2], "%S+") do
		BUILTIN_RET[B["LBF_" .. name]] = g[1]
	end
end
table.freeze(BUILTIN_RET)
local typeScratchBuf, typeScratchCap = buffer.create(64), 64

local function buildTypeMap(ctx: any, knownLibs: { [number]: boolean }?)
	local arena, nodes, kinds, lf, lc, lv, bindings, symbols =
		ctx.arena, ctx.nodes, ctx.kinds, ctx.listFirsts, ctx.listCounts, ctx.listValues, ctx.bindings, ctx.symbols
	local functionTypes, localTypes, exprTypes = ctx.functionTypes, ctx.localTypes, ctx.exprTypes
	local hostVec, udTypes, builtinCalls, globals, bytecode =
		ctx.opts.vectorType, ctx.userdataTypes, ctx.builtins, ctx.globals, ctx.bytecode
	local cb: ((string, string) -> number)? = ctx.opts.libraryMemberTypeCb
	local hasAliases = if ctx.hasTypeAliases == nil then true else ctx.hasTypeAliases
	local hasAnn, aliasDepth, sym = arena.hasTypeAnnotations, 0, ctx.symbolByName
	local vecSym, zeroSym, oneSym, ipairsSym, pairsSym =
		sym["vector"], sym["zero"], sym["one"], sym["ipairs"], sym["pairs"]
	local cX, cY, cZ, cXU, cYU, cZU = sym["x"], sym["y"], sym["z"], sym["X"], sym["Y"], sym["Z"]
	local typeAliases: { [number]: number }, aliasNames: { number }, aliasPrevs: { number } = {}, {}, {}
	local resLoc: { [number]: number }, resExpr: { [number]: number } =
		table.create(#bindings) :: any, table.create(#nodes) :: any
	local bcMemo: { [number]: number }, fnRetTy: { [number]: number }, seen: { [number]: number } = {}, {}, {}

	local function getTypeImpl(tyId: number, genList: number): (number, number)
		if tyId <= 0 then
			return if tyId < 0 then (BI_BC[-tyId] or TY_ANY) else TY_ANY, 0
		end
		local canMemo = genList == 0
		if canMemo and bcMemo[tyId] ~= nil then
			return bcMemo[tyId], 0
		end
		local k = kinds[tyId]
		if k == nil then
			return TY_ANY, 0
		end
		local ty, res, minBack = nodes[tyId], SIMPLE_AST_TY[k] or TY_ANY, 0
		if k == K.AstTypeReference and ty.prefix == 0 then
			local aid = if hasAliases then typeAliases[ty.name] else nil
			if aid and aid ~= 0 then
				local alias = nodes[aid]
				if seen[alias.name] ~= nil then
					return TY_ANY, seen[alias.name]
				end
				aliasDepth += 1
				seen[ty.name] = aliasDepth
				res, minBack = getTypeImpl(alias.type, alias.generics)
				seen[ty.name], aliasDepth = nil, aliasDepth - 1
			elseif genList == 0 or not Arena.listHasProp(arena, genList, "name", ty.name) then
				local ns = symbols[ty.name]
				if hostVec and ns == hostVec then
					res = TY_VEC
				elseif PRIM[ns] ~= nil then
					res = PRIM[ns]
				elseif udTypes[ns] ~= nil then
					bytecode:useUserdataType(udTypes[ns])
					res = T.LBC_TYPE_TAGGED_USERDATA_BASE + udTypes[ns]
				else
					res = T.LBC_TYPE_USERDATA
				end
			end
		elseif k == K.AstTypeUnion then
			local opt, rty = false, T.LBC_TYPE_INVALID
			if ty.types ~= 0 then
				for i = lf[ty.types], lf[ty.types] + lc[ty.types] - 1 do
					local et, sb = getTypeImpl(lv[i], genList)
					minBack = if sb ~= 0 and (minBack == 0 or sb < minBack) then sb else minBack
					if et == T.LBC_TYPE_NIL then
						opt = true
					elseif rty == T.LBC_TYPE_INVALID then
						rty = et
					elseif rty ~= et then
						rty = T.LBC_TYPE_INVALID
						break
					end
				end
			end
			if rty ~= T.LBC_TYPE_INVALID then
				res = bit32.bor(rty, if opt and rty ~= TY_ANY then T.LBC_TYPE_OPTIONAL_BIT else 0)
			end
		elseif k == K.AstTypeGroup then
			res, minBack = getTypeImpl(ty.type, genList)
		end
		if canMemo and (minBack == 0 or minBack > aliasDepth) then
			bcMemo[tyId] = res
		end
		return res, minBack
	end
	local function getFnType(fn: any): string
		if fn.args == 0 or lc[fn.args] == 0 then
			return ""
		end
		local af, ac, anyAnn = lf[fn.args], lc[fn.args], false
		for i = 0, ac - 1 do
			if bindings[lv[af + i]].annotation ~= 0 then
				anyAnn = true
				break
			end
		end
		if not anyAnn then
			return ""
		end
		local hasSelf = fn.self ~= 0
		local need = ac + (if hasSelf then 3 else 2)
		if need > typeScratchCap then
			while need > typeScratchCap do
				typeScratchCap *= 2
			end
			typeScratchBuf = buffer.create(typeScratchCap)
		end
		local buf, pos, nonAny = typeScratchBuf, 2, false
		buffer.writeu8(buf, 0, T.LBC_TYPE_FUNCTION)
		buffer.writeu8(buf, 1, bit32.band((if hasSelf then 1 else 0) + ac, 0xff))
		if hasSelf then
			buffer.writeu8(buf, 2, T.LBC_TYPE_TABLE)
			pos = 3
		end
		for i = 0, ac - 1 do
			local ann, ty = bindings[lv[af + i]].annotation, TY_ANY
			if ann ~= 0 then
				if hasAliases then
					table.clear(seen)
				end
				ty = getTypeImpl(ann, fn.generics)
			end
			nonAny = nonAny or ty ~= TY_ANY
			buffer.writeu8(buf, pos, ty)
			pos += 1
		end
		return if nonAny then buffer.readstring(buf, 0, pos) else ""
	end
	local function recTy(rMap: any, tMap: any, id: number, tyId: number, wAny: boolean): number
		if tyId == 0 then
			return TY_ANY
		end
		local bty: number
		if tyId < 0 then
			bty, rMap[id] = BI_BC[-tyId] or TY_ANY, tyId
		else
			if hasAliases and kinds[tyId] == K.AstTypeReference and nodes[tyId].prefix == 0 then
				local aid = typeAliases[nodes[tyId].name]
				if aid and aid ~= 0 then
					tyId = nodes[aid].type
				end
			end
			rMap[id] = tyId
			if bcMemo[tyId] ~= nil then
				bty = bcMemo[tyId]
			else
				if hasAliases then
					table.clear(seen)
					aliasDepth = 0
				end
				bty = getTypeImpl(tyId, 0)
			end
		end
		if wAny or bty ~= TY_ANY then
			tMap[id] = bty
		end
		return bty
	end
	local function tryIdx(eid: number): any?
		local rty = resExpr[eid]
		return if rty
				and rty > 0
				and kinds[rty] == K.AstTypeTable
				and nodes[rty].indexer ~= 0
			then nodes[nodes[rty].indexer]
			else nil
	end
	local function pushAliases(blockId: number): number
		local top, blk = #aliasNames, nodes[blockId]
		if blk and blk.body ~= 0 then
			for i = lf[blk.body], lf[blk.body] + lc[blk.body] - 1 do
				local sid = lv[i]
				if kinds[sid] == K.AstStatTypeAlias then
					local s = nodes[sid].name
					aliasNames[#aliasNames + 1], aliasPrevs[#aliasPrevs + 1], typeAliases[s] =
						s, typeAliases[s] or 0, sid
				end
			end
			if #aliasNames > top and next(bcMemo) ~= nil then
				table.clear(bcMemo)
			end
		end
		return top
	end
	local function popAliases(top: number)
		local popped = #aliasNames > top
		while #aliasNames > top do
			local n = #aliasNames
			typeAliases[aliasNames[n]], aliasNames[n], aliasPrevs[n] = aliasPrevs[n], nil, nil
		end
		if popped and next(bcMemo) ~= nil then
			table.clear(bcMemo)
		end
	end

	local visitStat: (number) -> ()
	local visitExpr: (number) -> ()
	local function visitList(lid: number)
		if lid ~= 0 then
			for i = lf[lid], lf[lid] + lc[lid] - 1 do
				visitExpr(lv[i])
			end
		end
	end
	local function bindCondLoc(node: any)
		local cl = node.conditionLocal
		if cl and cl ~= 0 and bindings[cl].annotation == 0 and resExpr[node.condition] ~= nil then
			resLoc[cl] = resExpr[node.condition]
		end
	end

	function visitExpr(nodeId: number)
		if nodeId == 0 then
			return
		end
		local k = kinds[nodeId]
		if k == nil then
			return
		elseif LIT_BI[k] ~= nil then
			local bt = LIT_BI[k]
			resExpr[nodeId], exprTypes[nodeId] = bt, BI_BC[-bt]
			return
		elseif k == K_Loc then
			local lid = nodes[nodeId]["local"]
			if hasAnn then
				local ann = bindings[lid].annotation
				if ann ~= 0 then
					local ty = if not hasAliases and bcMemo[ann] ~= nil
						then bcMemo[ann]
						else recTy(resExpr, exprTypes, nodeId, ann, true)
					resExpr[nodeId], exprTypes[nodeId] = ann, ty
					localTypes[lid] = if ty ~= TY_ANY then ty else localTypes[lid]
					return
				end
			end
			local resId = resLoc[lid]
			if resId ~= nil then
				if resId < 0 then
					local bty = BI_BC[-resId] or TY_ANY
					resExpr[nodeId], exprTypes[nodeId], localTypes[lid] = resId, bty, bty
				else
					localTypes[lid] = recTy(resExpr, exprTypes, nodeId, resId, true)
				end
			end
			return
		elseif k <= K.AstExprVarargs then
			if k == K.AstExprGroup then
				local inner = nodes[nodeId].expr
				visitExpr(inner)
				if resExpr[inner] ~= nil then
					recTy(resExpr, exprTypes, nodeId, resExpr[inner], true)
				end
			end
			return
		end
		local node = nodes[nodeId]
		if k == K_Bin then
			visitExpr(node.left)
			visitExpr(node.right)
			local op = node.op
			if CMP_OP[op] then
				resExpr[nodeId], exprTypes[nodeId] = BI_BOOL, TY_BOOL
			elseif op ~= "Concat" and op ~= "And" and op ~= "Or" then
				local lTy, lBc = resExpr[node.left], exprTypes[node.left]
				local rTy, rBc = resExpr[node.right], exprTypes[node.right]
				if lTy and lBc and rTy and rBc then
					local useL = lBc == TY_VEC or (lBc == TY_NUM and rBc == TY_NUM)
					local pTy = if useL then lTy elseif rBc == TY_VEC then rTy else nil
					local pBc = if useL then lBc elseif rBc == TY_VEC then rBc else nil
					if pTy ~= nil and pBc ~= nil then
						if pTy < 0 then
							resExpr[nodeId], exprTypes[nodeId] = pTy, pBc
						else
							recTy(resExpr, exprTypes, nodeId, pTy, true)
						end
					end
				end
			end
		elseif k == K_IdxN then
			visitExpr(node.expr)
			local idxSym, ety = node.index, resExpr[node.expr]
			if ety and ety > 0 and kinds[ety] == K.AstTypeTable and nodes[ety].props ~= 0 then
				for i = lf[nodes[ety].props], lf[nodes[ety].props] + lc[nodes[ety].props] - 1 do
					local prop = nodes[lv[i]]
					if prop.name == idxSym then
						recTy(resExpr, exprTypes, nodeId, prop.type, true)
						return
					end
				end
			end
			local isVecC = idxSym == cX
				or idxSym == cY
				or idxSym == cZ
				or idxSym == cXU
				or idxSym == cYU
				or idxSym == cZU
			if exprTypes[node.expr] == TY_VEC and isVecC then
				resExpr[nodeId], exprTypes[nodeId] = BI_NUM, TY_NUM
			elseif (cb ~= nil or vecSym ~= nil) and kinds[node.expr] == K_Glb then
				local objName = nodes[node.expr].name
				if (globals[objName] or GS_DEFAULT) == GS_DEFAULT then
					if objName == vecSym and (idxSym == zeroSym or idxSym == oneSym) then
						resExpr[nodeId], exprTypes[nodeId] = BI_VEC, TY_VEC
					elseif cb and knownLibs ~= nil and knownLibs[objName] == true then
						local ty = cb(symbols[objName], symbols[idxSym])
						if type(ty) == "number" and ty >= 0 and ty <= 255 and math.floor(ty) == ty then
							local baseTy = bit32.band(ty, bit32.bnot(T.LBC_TYPE_OPTIONAL_BIT))
							if baseTy ~= TY_ANY and baseTy ~= T.LBC_TYPE_INTEGER_DEPRECATED then
								if
									baseTy >= T.LBC_TYPE_TAGGED_USERDATA_BASE
									and baseTy < T.LBC_TYPE_TAGGED_USERDATA_END
									and bytecode
								then
									local udIdx = baseTy - T.LBC_TYPE_TAGGED_USERDATA_BASE
									if udIdx + 1 <= #bytecode.userdataTypes then
										bytecode:useUserdataType(udIdx)
									end
								end
								resExpr[nodeId], exprTypes[nodeId] = BC_TO_BI[ty] or resExpr[nodeId], ty
							end
						end
					end
				end
			end
		elseif k == K_Call then
			local bfid = builtinCalls[nodeId]
			if bfid ~= nil and bfid ~= 0 then
				local bt = BUILTIN_RET[bfid]
				if bt ~= nil then
					resExpr[nodeId], exprTypes[nodeId] = bt, BI_BC[-bt] or TY_ANY
				end
			elseif hasAnn and kinds[node.func] == K_Loc and fnRetTy[nodes[node.func]["local"]] ~= nil then
				recTy(resExpr, exprTypes, nodeId, fnRetTy[nodes[node.func]["local"]], true)
			end
			visitExpr(node.func)
			visitList(node.args)
		elseif k == K.AstExprIndexExpr then
			visitExpr(node.expr)
			visitExpr(node.index)
			local idx = tryIdx(node.expr)
			if idx then
				recTy(resExpr, exprTypes, nodeId, idx.resultType, true)
			end
		elseif k == K.AstExprTable then
			if node.items ~= 0 then
				for i = lf[node.items], lf[node.items] + lc[node.items] - 1 do
					local it = lv[i]
					if it.key ~= 0 then
						visitExpr(it.key)
					end
					visitExpr(it.value)
				end
			end
		elseif k == K.AstExprIfElse then
			visitExpr(node.condition)
			bindCondLoc(node)
			visitExpr(node.trueExpr)
			visitExpr(node.falseExpr)
			local tt, te = resExpr[node.trueExpr], exprTypes[node.trueExpr]
			if tt ~= nil and te ~= nil and te == exprTypes[node.falseExpr] then
				recTy(resExpr, exprTypes, nodeId, tt, true)
			end
		elseif k == K.AstExprUnary then
			visitExpr(node.expr)
			if node.op == "Not" then
				resExpr[nodeId], exprTypes[nodeId] = BI_BOOL, TY_BOOL
			elseif node.op == "Len" then
				resExpr[nodeId], exprTypes[nodeId] = BI_NUM, TY_NUM
			elseif
				node.op == "Minus"
				and resExpr[node.expr] ~= nil
				and (exprTypes[node.expr] == TY_VEC or exprTypes[node.expr] == TY_NUM)
			then
				recTy(resExpr, exprTypes, nodeId, resExpr[node.expr], true)
			end
		elseif k == K.AstExprFunction then
			local ft = if hasAnn then getFnType(node) else ""
			functionTypes[nodeId] = if ft ~= "" then ft else functionTypes[nodeId]
			visitStat(node.body)
		elseif k == K.AstExprTypeAssertion then
			visitExpr(node.expr)
			recTy(resExpr, exprTypes, nodeId, node.annotation, true)
		else
			walkChildren(arena, k, node, visitExpr, visitStat)
		end
	end

	function visitStat(nodeId: number)
		if nodeId == 0 then
			return
		end
		local k = kinds[nodeId]
		if k == nil then
			return
		end
		local node = nodes[nodeId]
		if k == K_Blk then
			local top = if hasAliases then pushAliases(nodeId) else 0
			if node.body ~= 0 then
				for i = lf[node.body], lf[node.body] + lc[node.body] - 1 do
					visitStat(lv[i])
				end
			end
			if hasAliases then
				popAliases(top)
			end
		elseif k == K_SLoc then
			visitList(node.values)
			if node.vars ~= 0 and node.values ~= 0 then
				local vf, ef = lf[node.vars], lf[node.values]
				for i = 0, math.min(lc[node.vars], lc[node.values]) - 1 do
					local vid, vty = lv[vf + i], resExpr[lv[ef + i]]
					if vty ~= nil and (not hasAnn or bindings[vid].annotation == 0) then
						resLoc[vid] = vty
					end
				end
			end
		elseif k == K_SIf then
			visitExpr(node.condition)
			bindCondLoc(node)
			visitStat(node.thenbody)
			visitStat(node.elsebody)
		elseif k == K.AstStatAssign or k == K.AstStatReturn then
			if k == K.AstStatAssign then
				visitList(node.vars)
			end
			visitList(node.values or node.list)
		elseif k == K.AstStatExpr or k == K.AstStatTypeFunction then
			visitExpr(node.expr or node.body)
		elseif k == K.AstStatFor then
			resLoc[node.var], localTypes[node.var] = BI_NUM, TY_NUM
			walkChildren(arena, k, node, visitExpr, visitStat)
		elseif k == K.AstStatLocalFunction then
			if hasAnn then
				local fn = nodes[node.func]
				if fn and fn.returnAnnotation ~= 0 and kinds[fn.returnAnnotation] == K.AstTypePackExplicit then
					local rp = nodes[fn.returnAnnotation]
					if rp.types ~= 0 and lc[rp.types] >= 1 then
						fnRetTy[node.name] = lv[lf[rp.types]]
					end
				end
			end
			visitExpr(node.func)
		elseif k == K.AstStatForIn then
			visitList(node.values)
			local vf, vc = if node.vars ~= 0 then lf[node.vars] else 0, if node.vars ~= 0 then lc[node.vars] else 0
			if vc == 2 and node.values ~= 0 and lc[node.values] == 1 then
				local v0, idx, isIpairs = lv[lf[node.values]], nil :: any, false
				if kinds[v0] == K_Call then
					local call = nodes[v0]
					if call.args ~= 0 and lc[call.args] == 1 and kinds[call.func] == K_Glb then
						local fn = nodes[call.func].name
						if (globals[fn] or GS_DEFAULT) == GS_DEFAULT and (fn == ipairsSym or fn == pairsSym) then
							idx, isIpairs = tryIdx(lv[lf[call.args]]), fn == ipairsSym
						end
					end
				else
					idx = tryIdx(v0)
				end
				if idx then
					recTy(resLoc, localTypes, lv[vf], if isIpairs then BI_NUM else idx.indexType, false)
					recTy(resLoc, localTypes, lv[vf + 1], idx.resultType, false)
				end
			end
			if vc > 0 and hasAnn then
				for i = 0, vc - 1 do
					local vid = lv[vf + i]
					if bindings[vid].annotation ~= 0 then
						recTy(resLoc, localTypes, vid, bindings[vid].annotation, false)
					end
				end
			end
			visitStat(node.body)
		elseif k == K.AstStatRepeat then
			local top = if hasAliases then pushAliases(node.body) else 0
			local bn = nodes[node.body]
			if bn and bn.body ~= 0 then
				for i = lf[bn.body], lf[bn.body] + lc[bn.body] - 1 do
					visitStat(lv[i])
				end
			end
			visitExpr(node.condition)
			if hasAliases then
				popAliases(top)
			end
		else
			if k == K.AstStatClass and node.declModifier == "None" then
				visitExpr(node.exprName)
			end
			walkChildren(arena, k, node, visitExpr, visitStat)
		end
	end

	if kinds[ctx.rootId] == K.AstExprFunction then
		visitExpr(ctx.rootId)
	elseif kinds[ctx.rootId] ~= nil then
		visitStat(ctx.rootId)
	end
end

-- Cost model (un-aliased bit32.* for native FASTCALL)
local K_LITERAL = 0xff
local EXTRA_LO: { number }, EXTRA_HI: { number } = table.create(256, 0), table.create(256, 0)
for m = 0, 254 do
	local lo, hi = 1, 0
	for b = 1, 3 do
		lo += if bit32.btest(m, bit32.lshift(1, b)) then bit32.lshift(1, b * 8) else 0
	end
	for b = 0, 3 do
		hi += if bit32.btest(m, bit32.lshift(1, b + 4)) then bit32.lshift(1, b * 8) else 0
	end
	EXTRA_LO[m + 1], EXTRA_HI[m + 1] = lo, hi
end
table.freeze(EXTRA_LO)
table.freeze(EXTRA_HI)
local function pAdd32(x: number, y: number): number
	local r = x + y
	local s = bit32.band(r, 0x80808080)
	return bit32.bor(bit32.bxor(r, s), s - bit32.rshift(s, 7))
end
local function addCost(hp: boolean, x: number, y: number): number
	return if x == 0 or y == 0 then x + y elseif not hp then (if x + y > 0x7f then 0x7f else x + y) else pAdd32(x, y)
end
local function addHi(x: number, y: number): number
	return if x == 0 or y == 0 then x + y else pAdd32(x, y)
end
local function addPair(hp: boolean, aLo: number, aHi: number, bLo: number, bHi: number): (number, number)
	return addCost(hp, aLo, bLo), addHi(aHi, bHi)
end
local function pMul32(a: number, b: number): number
	local bs = if b < 127 then b else 127
	local l, h = bs * bit32.band(a, 0x007f007f), bs * bit32.band(bit32.rshift(a, 8), 0x007f007f)
	local s = bit32.bor(bit32.band(h + 0x7f807f80, 0x80008000), bit32.rshift(bit32.band(l + 0x7f807f80, 0x80008000), 8))
	local m = bit32.bor(bit32.lshift(bit32.band(h, 0x007f007f), 8), bit32.band(l, 0x007f007f))
	return bit32.bor(m, s - bit32.rshift(s, 7))
end
local function isInt16(v: number): boolean
	return v >= -32767 and v <= 32767 and math.modf(v) == v
end
local function getTripCount(from: number, to: number, step: number): number
	if not (isInt16(from) and isInt16(to) and isInt16(step) and step ~= 0) then
		return -1
	end
	return if (step < 0 and to > from) or (step > 0 and to < from) then 0 else math.modf((to - from) / step) + 1
end
local function modelCost(
	ctx: any,
	rootId: number,
	varsListId: number,
	singleVarId: number,
	termCache: any?
): (number, number)
	local arena, nodes, kinds, lf, lc, lv =
		ctx.arena, ctx.nodes, ctx.kinds, ctx.listFirsts, ctx.listCounts, ctx.listValues
	local builtins, cT, cV = ctx.builtins, ctx.constTypes, ctx.constVals
	local hasBi, hasConst = ctx.hasBuiltins == true or ctx.inlineBuiltinTop > 0, ctx.foldedOnce == true
	local fConstFix = ctx.flags ~= nil and ctx.flags.LuauCompileConstantRecordFix == true
	local fIife = ctx.flags ~= nil and ctx.flags.LuauCompileConstantModelIife == true
	local varMasks: { [number]: number }, hasParams, resLo, resHi = {}, false, 0, 0
	if varsListId ~= 0 and lc[varsListId] > 0 then
		hasParams = true
		for i = 0, math.min(lc[varsListId], 7) - 1 do
			varMasks[lv[lf[varsListId] + i]] = bit32.lshift(1, i + 1)
		end
	elseif singleVarId ~= 0 then
		hasParams, varMasks[singleVarId] = true, 2
	end

	local visitStat: (number) -> ()
	local function span(id: number): (number, number)
		return if id ~= 0 then lf[id] else 0, if id ~= 0 then lc[id] else 0
	end
	local function accRes(lo: number, hi: number, _: number?)
		resLo, resHi = addCost(hasParams, resLo, lo), addHi(resHi, hi)
	end
	local function modelExpr(nodeId: number): (number, number, number)
		if hasConst then
			local ct = cT[nodeId]
			if ct ~= nil and (not fConstFix or ct ~= CT_Unk) then
				return 0, 0, K_LITERAL
			end
		end
		local k = kinds[nodeId]
		if k == nil then
			return 0, 0, 0
		elseif k <= K.AstExprVarargs then
			if k == K_Loc then
				return 0, 0, varMasks[nodes[nodeId]["local"]] or 0
			elseif k >= K.AstExprConstantNil and k <= K.AstExprConstantString then
				return 0, 0, K_LITERAL
			elseif k == K_Glb then
				return 1, 0, 0
			elseif k == K.AstExprGroup then
				return modelExpr(nodes[nodeId].expr)
			end
			return if k == K.AstExprVarargs then 3 else 0, 0, 0
		end
		local hp, node = hasParams, nodes[nodeId]
		if k == K_Bin then
			local lLo, lHi, lM = modelExpr(node.left)
			local rLo, rHi, rM = modelExpr(node.right)
			local mask, oLo, oHi = bit32.band(lM, rM), addCost(hp, lLo, rLo), addHi(lHi, rHi)
			if mask ~= K_LITERAL then
				oLo = addCost(hp, oLo, EXTRA_LO[mask + 1])
				if mask >= 16 then
					oHi = addHi(oHi, EXTRA_HI[mask + 1])
				end
			end
			return oLo, oHi, mask
		elseif k == K_IdxN then
			local inner = node.expr
			if kinds[inner] == K_Loc then
				local ct = if hasConst then cT[inner] else nil
				if ct == nil or (fConstFix and ct == CT_Unk) then
					return 1, 0, 0
				end
			end
			local eLo, eHi = modelExpr(inner)
			return addCost(hp, eLo, 1), eHi, 0
		elseif k == K_Call then
			local bfid = if hasBi then builtins[nodeId] else nil
			local isBi = bfid ~= nil and bfid ~= 0
			local af, ac = span(node.args)
			local biShort, cLo: number, cHi: number = isBi and ac <= 3, if isBi then 2 else 3, 0
			if not isBi then
				local fLo, fHi = modelExpr(node.func)
				cLo, cHi = addPair(hp, cLo, cHi, fLo, fHi)
			end
			for i = 0, ac - 1 do
				local aLo, aHi = modelExpr(lv[af + i])
				if aLo == 0 and aHi == 0 and not biShort then
					cLo = addCost(hp, cLo, 1)
				else
					cLo, cHi = addPair(hp, cLo, cHi, aLo, aHi)
				end
			end
			if fIife then
				local fnId = CompilerFolding.unwrapExprOfType(arena, node.func, K.AstExprFunction)
				if fnId ~= 0 then
					local svM, svP, svL, svH = varMasks, hasParams, resLo, resHi
					varMasks, hasParams, resLo, resHi = {}, false, 0, 0
					visitStat(nodes[fnId].body)
					local iLo, iHi = resLo, resHi
					varMasks, hasParams, resLo, resHi = svM, svP, svL, svH
					cLo, cHi = addPair(hp, cLo, cHi, iLo, iHi)
				end
			end
			return cLo, cHi, 0
		elseif k == K.AstExprIndexExpr then
			local eLo, eHi = modelExpr(node.expr)
			local iLo, iHi = modelExpr(node.index)
			return addCost(hp, addCost(hp, eLo, iLo), 1), addHi(eHi, iHi), 0
		elseif k == K.AstExprTable then
			local cLo: number, cHi: number = 10, 0
			if node.items ~= 0 then
				for i = lf[node.items], lf[node.items] + lc[node.items] - 1 do
					local it = lv[i]
					if it.key ~= 0 then
						local kLo, kHi = modelExpr(it.key)
						cLo, cHi = addPair(hp, cLo, cHi, kLo, kHi)
					end
					local vLo, vHi = modelExpr(it.value)
					cLo, cHi = addPair(hp, cLo, cHi, addCost(hp, vLo, 1), vHi)
				end
			end
			return cLo, cHi, 0
		elseif k == K.AstExprUnary then
			local eLo, eHi, eM = modelExpr(node.expr)
			if eM == K_LITERAL then
				return eLo, eHi, K_LITERAL
			end
			return addCost(hp, eLo, EXTRA_LO[eM + 1]), if eM >= 16 then addHi(eHi, EXTRA_HI[eM + 1]) else eHi, eM
		elseif k == K.AstExprFunction then
			return 10, 0, 0
		elseif k == K.AstExprTypeAssertion or k == K.AstExprInstantiate then
			return modelExpr(node.expr)
		elseif k == K.AstExprIfElse then
			local cLo, cHi, cM = modelExpr(node.condition)
			local cl = node.conditionLocal
			if cl and cl ~= 0 and cM ~= 0 then
				varMasks[cl] = cM
			end
			local tLo, tHi = modelExpr(node.trueExpr)
			local fLo, fHi = modelExpr(node.falseExpr)
			return addCost(hp, addCost(hp, cLo, tLo), addCost(hp, fLo, 2)), addHi(addHi(cHi, tHi), fHi), 0
		elseif k == K.AstExprInterpString then
			local cLo: number, cHi: number = 3, 0
			if node.expressions ~= 0 then
				for i = lf[node.expressions], lf[node.expressions] + lc[node.expressions] - 1 do
					local sLo, sHi = modelExpr(lv[i])
					cLo, cHi = addPair(hp, cLo, cHi, sLo, sHi)
				end
			end
			return cLo, cHi, 0
		end
		return 0, 0, 0
	end
	local function loopCost(bodyId: number, iterLo: number, iterHi: number, factor: number)
		local svLo, svHi, hp = resLo, resHi, hasParams
		resLo, resHi = 0, 0
		visitStat(bodyId)
		local sumLo, sumHi = addCost(hp, resLo, iterLo), addHi(resHi, iterHi)
		local bodyLo = if sumLo == 0
			then 0
			elseif not hp then math.min(0x7f, sumLo * math.min(factor, 127))
			else pMul32(sumLo, factor)
		resLo, resHi = addCost(hp, svLo, bodyLo), if sumHi ~= 0 then addHi(svHi, pMul32(sumHi, factor)) else svHi
	end
	local function accExpr(id: number)
		if id ~= 0 then
			accRes(modelExpr(id))
		end
	end
	local function accList(listId: number)
		if listId ~= 0 then
			for i = lf[listId], lf[listId] + lc[listId] - 1 do
				accRes(modelExpr(lv[i]))
			end
		end
	end
	function visitStat(nodeId: number)
		local hp = hasParams
		if nodeId == 0 or (not hp and resLo == 0x7f) or (resLo == 0x7f7f7f7f and resHi == 0x7f7f7f7f) then
			return
		end
		local k = kinds[nodeId]
		if k == nil then
			return
		elseif k == K.AstStatBreak or k == K.AstStatContinue then
			resLo = addCost(hp, resLo, 1)
			return
		end
		local node = nodes[nodeId]
		if k == K_Blk then
			if node.body ~= 0 then
				local f, n = lf[node.body], lc[node.body]
				for i = 0, n - 1 do
					if (not hp and resLo == 0x7f) or (resLo == 0x7f7f7f7f and resHi == 0x7f7f7f7f) then
						break
					end
					local sid = lv[f + i]
					visitStat(sid)
					if
						i < n - 1
						and TERM_K[kinds[sid]]
						and CompilerFolding.alwaysTerminates(arena, cT, cV, sid, termCache)
					then
						break
					end
				end
			end
		elseif k == K_SLoc then
			if node.values ~= 0 then
				local ef, ec = lf[node.values], lc[node.values]
				local vf, vc = span(node.vars)
				for i = 0, ec - 1 do
					local lo, hi, mask = modelExpr(lv[ef + i])
					if mask ~= 0 and i < vc then
						varMasks[lv[vf + i]] = mask
					end
					accRes(lo, hi)
				end
			end
		elseif k == K_SIf then
			local cid = node.condition
			if node.conditionLocal and node.conditionLocal ~= 0 then
				local _, _, m = modelExpr(cid)
				if m ~= 0 then
					varMasks[node.conditionLocal] = m
				end
			end
			if hasConst then
				local ct = cT[cid]
				if ct ~= nil and ct ~= CT_Unk then
					local br = if ct == CT_Nil or (ct == CT_Bool and cV[cid] == false)
						then node.elsebody
						else node.thenbody
					visitStat(br)
					return
				end
			end
			local cLo, cHi = modelExpr(cid)
			accRes(addCost(hp, cLo, if node.elsebody ~= 0 and kinds[node.elsebody] ~= K_SIf then 2 else 1), cHi)
			visitStat(node.thenbody)
			visitStat(node.elsebody)
		elseif k == K.AstStatAssign then
			local vf, vc = span(node.vars)
			local ef, ec = span(node.values)
			for i = 0, vc - 1 do
				local vid = lv[vf + i]
				local lid = if kinds[vid] == K_Loc then nodes[vid]["local"] else nil
				if lid ~= nil and varMasks[lid] ~= nil then
					varMasks[lid] = 0
				end
			end
			for i = 0, math.max(vc, ec) - 1 do
				local acLo: number, acHi: number = 0, 0
				if i < vc then
					acLo, acHi = modelExpr(lv[vf + i])
				end
				if i < ec then
					local eLo, eHi = modelExpr(lv[ef + i])
					acLo, acHi = addPair(hp, acLo, acHi, eLo, eHi)
				end
				if bit32.band(acLo, 0x7f) == 0 then
					resLo = addCost(hp, resLo, 1)
				else
					accRes(acLo, acHi)
				end
			end
		elseif k == K.AstStatExpr or k == K.AstStatLocalFunction or k == K.AstStatTypeFunction then
			accExpr(node.expr or node.func or node.body)
		elseif k == K.AstStatReturn then
			accList(node.list)
		elseif k == K.AstStatCompoundAssign then
			local isLoc = kinds[node.var] == K_Loc
			if isLoc and varMasks[nodes[node.var]["local"]] ~= nil then
				varMasks[nodes[node.var]["local"]] = 0
			end
			local vLo, vHi = modelExpr(node.var)
			local eLo, eHi = modelExpr(node.value)
			accRes(addCost(hp, addCost(hp, if isLoc then 1 else 2, vLo), eLo), addHi(vHi, eHi))
		elseif k == K.AstStatFor then
			accExpr(node.from)
			accExpr(node.to)
			accExpr(node.step)
			local tc = -1
			if cT[node.from] == CT_Num and cT[node.to] == CT_Num and (node.step == 0 or cT[node.step] == CT_Num) then
				tc = getTripCount(cV[node.from], cV[node.to], if node.step ~= 0 then cV[node.step] else 1)
			end
			loopCost(node.body, 1, 0, if tc < 0 then 3 else tc)
		elseif k == K.AstStatFunction then
			accExpr(node.name)
			accExpr(node.func)
		elseif k == K.AstStatForIn then
			accList(node.values)
			loopCost(node.body, 1, 0, 3)
		elseif k == K.AstStatWhile or k == K.AstStatRepeat then
			local cLo, cHi, cM = modelExpr(node.condition)
			if k == K.AstStatWhile and node.conditionLocal and node.conditionLocal ~= 0 and cM ~= 0 then
				varMasks[node.conditionLocal] = cM
			end
			loopCost(node.body, cLo, cHi, 3)
		elseif k == K.AstStatClass then
			if node.declModifier == "None" then
				accExpr(node.exprName)
			end
			walkChildren(arena, k, node, accExpr, visitStat)
		end
	end

	visitStat(rootId)
	return resLo, resHi
end

local function computeCost(lo: number, hi: number, varsConst: { boolean }?, varCount: number): number
	local cost = bit32.band(lo, 0x7f)
	if cost == 0x7f or not varsConst then
		return cost
	end
	for i = 1, math.min(varCount, 7) do
		if varsConst[i] then
			cost -= bit32.band(bit32.rshift(if i <= 3 then lo else hi, if i <= 3 then i * 8 else (i - 4) * 8), 0x7f)
		end
	end
	return cost
end

return table.freeze({
	buildTypeMap = buildTypeMap,
	modelCost = modelCost,
	computeCost = computeCost,
	getTripCount = getTripCount,
})
