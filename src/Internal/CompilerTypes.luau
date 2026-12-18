--!strict
--!optimize 2
--!native
-- Luau 0.750 Types and CostModel (CompileSyntax flat-vector edition).
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local BytecodeDefs = require("./BytecodeDefs")
local CompilerBuiltins = require("./CompilerBuiltins")
local CompilerFolding = require("./CompilerFolding")
local CompileSyntax = require("./CompileSyntax")

type CompileTree = CompileSyntax.CompileTree
local T, B = BytecodeDefs.Types, BytecodeDefs.Builtins :: { [string]: number }
local GS_DEFAULT = CompilerBuiltins.GlobalState.Default
local walkChildren, TERM_K = CompilerBuiltins.walkChildren, CompilerFolding.TERM_K
local TY_BOOL, TY_NUM, TY_STR, TY_VEC, TY_ANY =
	T.LBC_TYPE_BOOLEAN, T.LBC_TYPE_NUMBER, T.LBC_TYPE_STRING, T.LBC_TYPE_VECTOR, T.LBC_TYPE_ANY
const CT_Unk = 0
const CT_Nil = 1
const CT_Bool = 2
const CT_Num = 3

-- CompileSyntax node kind constants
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
const ExprUnaryLen = 22
const ExprBinaryAdd = 23
const ExprBinaryConcat = 30
const ExprBinaryCompareNe = 31
const ExprBinaryCompareGe = 36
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
const StatTypeFunction = 54
const StatCompoundAdd = 55
const StatCompoundConcat = 62
const StatClass = 63
const TypeReference = 64
const TypeTable = 65
const TypeUnion = 66
const TypeGroup = 67
const TypeFunction = 68
const TypeOptional = 70
const TypeSingletonBool = 71
const TypeSingletonString = 72
const TypePackExplicit = 75

const BI_BOOL = -1
const BI_NUM = -2
const BI_STR = -4
const BI_VEC = -5
local BI_BC: { number } = table.freeze({ TY_BOOL, TY_NUM, TY_ANY, TY_STR, TY_VEC })
local PRIM: { [string]: number } = { ["nil"] = T.LBC_TYPE_NIL, boolean = TY_BOOL, number = TY_NUM, string = TY_STR }
PRIM.thread, PRIM.buffer, PRIM.vector, PRIM.any, PRIM.unknown =
	T.LBC_TYPE_THREAD, T.LBC_TYPE_BUFFER, TY_VEC, TY_ANY, TY_ANY
table.freeze(PRIM)

local SIMPLE_AST_TY: { [number]: number } = table.freeze({
	[TypeTable] = T.LBC_TYPE_TABLE,
	[TypeFunction] = T.LBC_TYPE_FUNCTION,
	[TypeSingletonBool] = TY_BOOL,
	[TypeSingletonString] = TY_STR,
})
local LIT_BI: { [number]: number } = table.freeze({
	[ExprConstantNumber] = BI_NUM,
	[ExprConstantString] = BI_STR,
	[ExprConstantBool] = BI_BOOL,
	[ExprInterpString] = BI_STR,
})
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

local function getCtxTbl(ctx: any, key: string, preSize: number?): any
	local t = ctx[key]
	if t == nil then
		t = if preSize then table.create(preSize) else {}
		ctx[key] = t
		ctx._hasLazy = true
	elseif next(t) ~= nil then
		table.clear(t)
		ctx._hasLazy = true
	end
	return t
end

local function listContains(lists: { number }, lid: number, target: number): boolean
	local c = lists[lid]
	for i = lid + 1, lid + c do
		if lists[i] == target then
			return true
		end
	end
	return false
end

-- Module-level hoisted state for buildTypeMap (zero per-compile closure allocations).
local tmActive = false
local tmTree: CompileTree = nil :: any
local tmNodes: { vector } = nil :: any
local tmLists: { number } = nil :: any
local tmStrings: { string } = nil :: any
local tmLAnn: { number } = nil :: any
local tmFuncRecs: { CompileSyntax.FunctionRecord } = nil :: any
local tmAliases: { CompileSyntax.AliasRecord } = nil :: any
local tmFnTypes: { [number]: string } = nil :: any
local tmLocTypes: { [number]: number } = nil :: any
local tmExprTypes: { [number]: number } = nil :: any
local tmResLoc: { [number]: number } = nil :: any
local tmResExpr: { [number]: number } = nil :: any
local tmBuiltins: { [number]: number } = nil :: any
local tmGlobals: { [number]: number } = nil :: any
local tmBc: any = nil
local tmKnownLibs: { [number]: boolean }? = nil
local tmCb: ((string, string) -> number)? = nil
local tmHostVec: string? = nil
local tmUdTypes: { [string]: number } = nil :: any
local tmHasAnn = false
local tmHasAliases = false
local tmAliasDepth = 0
local tmWorkTop = 0
local tmVecSym: number?, tmZeroSym: number?, tmOneSym: number? = nil, nil, nil
local tmIpairsSym: number?, tmPairsSym: number? = nil, nil
local tmCX: number?, tmCY: number?, tmCZ: number?, tmCXU: number?, tmCYU: number?, tmCZU: number? =
	nil, nil, nil, nil, nil, nil
local tmTypeAliases: { [number]: number } = nil :: any
local tmAliasNames: { number } = nil :: any
local tmAliasPrevs: { number } = nil :: any
local tmBcMemo: { [number]: number } = nil :: any
local tmFnRetTy: { [number]: number } = nil :: any
local tmSeen: { [number]: any } = nil :: any
local tmWorkTy: { number } = nil :: any
local tmWorkAlias: { number } = nil :: any
local tmWorkMemo: { boolean } = nil :: any

local function tmGetTypeImpl(tyId: number, genList: number): (number, number)
	local base, curTy, curGen = tmWorkTop, tyId, genList
	local res, minBack = TY_ANY, 0
	while true do
		if curTy <= 0 then
			res = if curTy < 0 then (BI_BC[-curTy] or TY_ANY) else TY_ANY
			break
		end
		local canMemo = curGen <= 1
		if canMemo and tmBcMemo[curTy] ~= nil then
			res = tmBcMemo[curTy]
			break
		end
		local d = tmNodes[curTy]
		if not d then
			res = TY_ANY
			break
		end
		local k = d.x
		if k == TypeReference and d.z == 0 then
			local nameSym = d.y
			local aid = if tmHasAliases then tmTypeAliases[nameSym] else nil
			if aid and aid ~= 0 then
				local alias = tmAliases[aid]
				if tmSeen[alias.name] ~= nil then
					res, minBack = TY_ANY, tmSeen[alias.name]
					break
				end
				tmAliasDepth += 1
				tmSeen[nameSym] = tmAliasDepth
				tmWorkTop += 1
				tmWorkTy[tmWorkTop] = curTy
				tmWorkAlias[tmWorkTop] = nameSym
				tmWorkMemo[tmWorkTop] = canMemo
				curTy, curGen = alias.type, alias.generics
				continue
			elseif curGen <= 1 or not listContains(tmLists, curGen, nameSym) then
				local ns = tmStrings[nameSym]
				if tmHostVec and ns == tmHostVec then
					res = TY_VEC
				elseif PRIM[ns] ~= nil then
					res = PRIM[ns]
				elseif tmUdTypes[ns] ~= nil then
					tmBc:useUserdataType(tmUdTypes[ns])
					res = T.LBC_TYPE_TAGGED_USERDATA_BASE + tmUdTypes[ns]
				else
					res = T.LBC_TYPE_USERDATA
				end
			else
				res = TY_ANY
			end
		elseif k == TypeGroup then
			tmWorkTop += 1
			tmWorkTy[tmWorkTop] = curTy
			tmWorkAlias[tmWorkTop] = 0
			tmWorkMemo[tmWorkTop] = canMemo
			curTy = d.y
			continue
		elseif k == TypeOptional then
			if d.y == 0 then
				res = T.LBC_TYPE_NIL
			else
				local et, sb = tmGetTypeImpl(d.y, curGen)
				minBack = if sb ~= 0 and (minBack == 0 or sb < minBack) then sb else minBack
				if et == T.LBC_TYPE_NIL then
					res = T.LBC_TYPE_NIL
				elseif et ~= TY_ANY then
					res = bit32.bor(et, T.LBC_TYPE_OPTIONAL_BIT)
				else
					res = TY_ANY
				end
			end
		elseif k == TypeUnion then
			local opt, rty = false, T.LBC_TYPE_INVALID
			local tl = d.y
			local tc = tmLists[tl]
			for i = tl + 1, tl + tc do
				local et, sb = tmGetTypeImpl(tmLists[i], curGen)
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
			if rty ~= T.LBC_TYPE_INVALID then
				res = bit32.bor(rty, if opt and rty ~= TY_ANY then T.LBC_TYPE_OPTIONAL_BIT else 0)
			else
				res = TY_ANY
			end
		else
			res = SIMPLE_AST_TY[k] or TY_ANY
		end
		if canMemo and (minBack == 0 or minBack > tmAliasDepth) then
			tmBcMemo[curTy] = res
		end
		break
	end
	while tmWorkTop > base do
		local fTy, fAlias, fMemo = tmWorkTy[tmWorkTop], tmWorkAlias[tmWorkTop], tmWorkMemo[tmWorkTop]
		tmWorkTop -= 1
		if fAlias ~= 0 then
			tmSeen[fAlias], tmAliasDepth = nil, tmAliasDepth - 1
		end
		if fMemo and (minBack == 0 or minBack > tmAliasDepth) then
			tmBcMemo[fTy] = res
		end
	end
	return res, minBack
end

local function tmGetFnType(fnRec: CompileSyntax.FunctionRecord): string
	local aList = fnRec.args
	local ac = tmLists[aList]
	if ac == 0 then
		return ""
	end
	local anyAnn = false
	for i = aList + 1, aList + ac do
		if tmLAnn[tmLists[i]] ~= 0 then
			anyAnn = true
			break
		end
	end
	if not anyAnn then
		return ""
	end
	local hasSelf = fnRec.self ~= 0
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
	for i = aList + 1, aList + ac do
		local ann, ty = tmLAnn[tmLists[i]], TY_ANY
		if ann ~= 0 then
			if tmHasAliases then
				table.clear(tmSeen)
			end
			ty = tmGetTypeImpl(ann, fnRec.generics)
		end
		nonAny = nonAny or ty ~= TY_ANY
		buffer.writeu8(buf, pos, ty)
		pos += 1
	end
	return if nonAny then buffer.readstring(buf, 0, pos) else ""
end

local function tmRecTy(rMap: any, tMap: any, id: number, tyId: number, wAny: boolean): number
	if tyId == 0 then
		return TY_ANY
	end
	local bty: number
	if tyId < 0 then
		bty, rMap[id] = BI_BC[-tyId] or TY_ANY, tyId
	else
		if tmHasAliases then
			local td = tmNodes[tyId]
			if td.x == TypeReference and td.z == 0 then
				local aid = tmTypeAliases[td.y]
				if aid and aid ~= 0 then
					tyId = tmAliases[aid].type
				end
			end
		end
		rMap[id] = tyId
		if tmBcMemo[tyId] ~= nil then
			bty = tmBcMemo[tyId]
		else
			if tmHasAliases then
				table.clear(tmSeen)
				tmAliasDepth = 0
			end
			bty = tmGetTypeImpl(tyId, 1)
		end
	end
	if wAny or bty ~= TY_ANY then
		tMap[id] = bty
	end
	return bty
end

local function tmTryIdx(eid: number): number
	local rty = tmResExpr[eid]
	if rty and rty > 0 then
		local d = tmNodes[rty]
		if d.x == TypeTable and d.z ~= 0 then
			return d.z
		end
	end
	return 0
end

local function tmPushAliases(blockId: number): number
	local top = #tmAliasNames
	local bl = tmNodes[blockId].y
	local bc = tmLists[bl]
	for i = bl + 1, bl + bc do
		local sid = tmLists[i]
		local sd = tmNodes[sid]
		if sd.x == StatTypeAlias then
			local aid = sd.y
			local s = tmAliases[aid].name
			tmAliasNames[#tmAliasNames + 1], tmAliasPrevs[#tmAliasPrevs + 1], tmTypeAliases[s] =
				s, tmTypeAliases[s] or 0, aid
		end
	end
	if #tmAliasNames > top and next(tmBcMemo) ~= nil then
		table.clear(tmBcMemo)
	end
	return top
end

local function tmPopAliases(top: number)
	local popped = #tmAliasNames > top
	while #tmAliasNames > top do
		local n = #tmAliasNames
		tmTypeAliases[tmAliasNames[n]], tmAliasNames[n], tmAliasPrevs[n] = tmAliasPrevs[n], nil, nil
	end
	if popped and next(tmBcMemo) ~= nil then
		table.clear(tmBcMemo)
	end
end

local tmVisitStat: (number) -> ()
local tmVisitExpr: (number) -> ()

local function tmVisitList(lid: number)
	local n = tmLists[lid]
	for i = lid + 1, lid + n do
		tmVisitExpr(tmLists[i])
	end
end

local function tmBindCondLoc(condId: number, cl: number)
	if cl ~= 0 and tmLAnn[cl] == 0 and tmResExpr[condId] ~= nil then
		tmResLoc[cl] = tmResExpr[condId]
	end
end

function tmVisitExpr(nodeId: number)
	if nodeId == 0 then
		return
	end
	local d = tmNodes[nodeId]
	if not d then
		return
	end
	local k = d.x
	local bt = LIT_BI[k]
	if bt ~= nil then
		tmResExpr[nodeId], tmExprTypes[nodeId] = bt, BI_BC[-bt]
		return
	elseif k == ExprLocal then
		local lid = d.y
		if tmHasAnn then
			local ann = tmLAnn[lid]
			if ann ~= 0 then
				local ty: number
				if not tmHasAliases and tmBcMemo[ann] ~= nil then
					ty = tmBcMemo[ann]
					tmResExpr[nodeId], tmExprTypes[nodeId] = ann, ty
				else
					ty = tmRecTy(tmResExpr, tmExprTypes, nodeId, ann, true)
				end
				tmLocTypes[lid] = if ty ~= TY_ANY then ty else tmLocTypes[lid]
				return
			end
		end
		local resId = tmResLoc[lid]
		if resId ~= nil then
			if resId < 0 then
				local bty = BI_BC[-resId] or TY_ANY
				tmResExpr[nodeId], tmExprTypes[nodeId], tmLocTypes[lid] = resId, bty, bty
			else
				tmLocTypes[lid] = tmRecTy(tmResExpr, tmExprTypes, nodeId, resId, true)
			end
		end
		return
	elseif k <= ExprVarargs then
		if k == ExprGroup then
			local inner = d.y
			tmVisitExpr(inner)
			if tmResExpr[inner] ~= nil then
				tmRecTy(tmResExpr, tmExprTypes, nodeId, tmResExpr[inner], true)
			end
		end
		return
	end
	if k >= ExprBinaryAdd and k <= ExprBinaryOr then
		tmVisitExpr(d.y)
		tmVisitExpr(d.z)
		if k >= ExprBinaryCompareNe and k <= ExprBinaryCompareGe then
			tmResExpr[nodeId], tmExprTypes[nodeId] = BI_BOOL, TY_BOOL
		elseif k < ExprBinaryConcat then
			local lTy, lBc = tmResExpr[d.y], tmExprTypes[d.y]
			local rTy, rBc = tmResExpr[d.z], tmExprTypes[d.z]
			if lTy and lBc and rTy and rBc then
				local useL = lBc == TY_VEC or (lBc == rBc and lBc == TY_NUM)
				local pTy: number? = if useL then lTy elseif rBc == TY_VEC then rTy else nil
				local pBc: number? = if useL then lBc elseif rBc == TY_VEC then rBc else nil
				if pTy ~= nil and pBc ~= nil then
					if pTy < 0 then
						tmResExpr[nodeId], tmExprTypes[nodeId] = pTy, pBc
					else
						tmRecTy(tmResExpr, tmExprTypes, nodeId, pTy, true)
					end
				end
			end
		end
	elseif k == ExprIndexName then
		local inner = d.y
		tmVisitExpr(inner)
		local idxSym, ety = d.z, tmResExpr[inner]
		if ety and ety > 0 then
			local td = tmNodes[ety]
			if td.x == TypeTable then
				local pl = td.y
				local pc = tmLists[pl]
				for i = 0, pc - 1 do
					local base = pl + i * 2
					if tmLists[base + 1] == idxSym then
						tmRecTy(tmResExpr, tmExprTypes, nodeId, tmLists[base + 2], true)
						return
					end
				end
			end
		end
		local isVecC = idxSym == tmCX
			or idxSym == tmCY
			or idxSym == tmCZ
			or idxSym == tmCXU
			or idxSym == tmCYU
			or idxSym == tmCZU
		if tmExprTypes[inner] == TY_VEC and isVecC then
			tmResExpr[nodeId], tmExprTypes[nodeId] = BI_NUM, TY_NUM
		elseif (tmCb ~= nil or tmVecSym ~= nil) and tmNodes[inner].x == ExprGlobal then
			local objName = tmNodes[inner].y
			if (tmGlobals[objName] or GS_DEFAULT) == GS_DEFAULT then
				if objName == tmVecSym and (idxSym == tmZeroSym or idxSym == tmOneSym) then
					tmResExpr[nodeId], tmExprTypes[nodeId] = BI_VEC, TY_VEC
				elseif tmCb and tmKnownLibs ~= nil and tmKnownLibs[objName] == true then
					local ty = tmCb(tmStrings[objName], tmStrings[idxSym])
					if type(ty) == "number" and ty >= 0 and ty <= 255 and math.floor(ty) == ty then
						local baseTy = bit32.band(ty, bit32.bnot(T.LBC_TYPE_OPTIONAL_BIT))
						if baseTy ~= TY_ANY and baseTy ~= T.LBC_TYPE_INTEGER_DEPRECATED then
							if
								baseTy >= T.LBC_TYPE_TAGGED_USERDATA_BASE
								and baseTy < T.LBC_TYPE_TAGGED_USERDATA_END
								and tmBc
							then
								local udIdx = baseTy - T.LBC_TYPE_TAGGED_USERDATA_BASE
								if udIdx + 1 <= #tmBc.userdataTypes then
									tmBc:useUserdataType(udIdx)
								end
							end
							tmResExpr[nodeId], tmExprTypes[nodeId] = BC_TO_BI[ty] or tmResExpr[nodeId], ty
						end
					end
				end
			end
		end
	elseif k == ExprCall or k == ExprMethodCall or k == ExprTableCall then
		local bfid = tmBuiltins[nodeId]
		if bfid ~= nil and bfid ~= 0 then
			local bt2 = BUILTIN_RET[bfid]
			if bt2 ~= nil then
				tmResExpr[nodeId], tmExprTypes[nodeId] = bt2, BI_BC[-bt2] or TY_ANY
			end
		elseif tmHasAnn then
			local fd = tmNodes[d.y]
			if fd.x == ExprLocal and tmFnRetTy[fd.y] ~= nil then
				tmRecTy(tmResExpr, tmExprTypes, nodeId, tmFnRetTy[fd.y], true)
			end
		end
		tmVisitExpr(d.y)
		tmVisitList(d.z)
	elseif k == ExprIndexExpr then
		tmVisitExpr(d.y)
		tmVisitExpr(d.z)
		local idxId = tmTryIdx(d.y)
		if idxId ~= 0 then
			tmRecTy(tmResExpr, tmExprTypes, nodeId, tmNodes[idxId].z, true)
		end
	elseif k == ExprTable then
		local lid = d.y
		local n = tmLists[lid]
		for i = 0, n - 1 do
			local base = lid + i * 3
			local key = tmLists[base + 2]
			if key ~= 0 then
				tmVisitExpr(key)
			end
			tmVisitExpr(tmLists[base + 3])
		end
	elseif k == ExprIfElse then
		local d2 = tmNodes[nodeId + 1]
		tmVisitExpr(d.y)
		tmBindCondLoc(d.y, d2.y)
		tmVisitExpr(d.z)
		tmVisitExpr(d2.x)
		local tt, te = tmResExpr[d.z], tmExprTypes[d.z]
		if tt ~= nil and te ~= nil and te == tmExprTypes[d2.x] then
			tmRecTy(tmResExpr, tmExprTypes, nodeId, tt, true)
		end
	elseif k >= ExprUnaryNot and k <= ExprUnaryLen then
		tmVisitExpr(d.y)
		if k == ExprUnaryNot then
			tmResExpr[nodeId], tmExprTypes[nodeId] = BI_BOOL, TY_BOOL
		elseif k == ExprUnaryLen then
			tmResExpr[nodeId], tmExprTypes[nodeId] = BI_NUM, TY_NUM
		elseif tmResExpr[d.y] ~= nil and (tmExprTypes[d.y] == TY_VEC or tmExprTypes[d.y] == TY_NUM) then
			tmRecTy(tmResExpr, tmExprTypes, nodeId, tmResExpr[d.y], true)
		end
	elseif k == ExprFunction then
		local ft = if tmHasAnn then tmGetFnType(tmFuncRecs[d.z]) else ""
		tmFnTypes[nodeId] = if ft ~= "" then ft else tmFnTypes[nodeId]
		tmVisitStat(d.y)
	elseif k == ExprTypeAssertion then
		tmVisitExpr(d.y)
		tmRecTy(tmResExpr, tmExprTypes, nodeId, d.z, true)
	else
		walkChildren(tmTree, nodeId, k, tmVisitExpr, tmVisitStat)
	end
end

function tmVisitStat(nodeId: number)
	if nodeId == 0 then
		return
	end
	local d = tmNodes[nodeId]
	if not d then
		return
	end
	local k = d.x
	if k == StatBlock then
		local top = if tmHasAliases then tmPushAliases(nodeId) else 0
		local bl = d.y
		local bc = tmLists[bl]
		for i = bl + 1, bl + bc do
			tmVisitStat(tmLists[i])
		end
		if tmHasAliases then
			tmPopAliases(top)
		end
	elseif k == StatLocal then
		local vList, eList = d.y, d.z
		tmVisitList(eList)
		local mn = math.min(tmLists[vList], tmLists[eList])
		for i = 1, mn do
			local vid, vty = tmLists[vList + i], tmResExpr[tmLists[eList + i]]
			if vty ~= nil and (not tmHasAnn or tmLAnn[vid] == 0) then
				tmResLoc[vid] = vty
			end
		end
	elseif k == StatIf then
		local d2 = tmNodes[nodeId + 1]
		tmVisitExpr(d.y)
		tmBindCondLoc(d.y, d2.y)
		tmVisitStat(d.z)
		if d2.x ~= 0 then
			tmVisitStat(d2.x)
		end
	elseif k == StatAssign then
		tmVisitList(d.y)
		tmVisitList(d.z)
	elseif k == StatReturn then
		tmVisitList(d.y)
	elseif k == StatExpr or k == StatTypeFunction then
		tmVisitExpr(d.y)
	elseif k == StatFor then
		tmResLoc[d.y], tmLocTypes[d.y] = BI_NUM, TY_NUM
		local d2 = tmNodes[nodeId + 1]
		tmVisitExpr(d.z)
		tmVisitExpr(d2.x)
		if d2.y ~= 0 then
			tmVisitExpr(d2.y)
		end
		tmVisitStat(d2.z)
	elseif k == StatLocalFunction then
		if tmHasAnn then
			local fnData = tmNodes[d.z]
			if fnData and fnData.x == ExprFunction then
				local retAnn = tmFuncRecs[fnData.z].returnAnnotation
				if retAnn ~= 0 then
					local rpd = tmNodes[retAnn]
					if rpd.x == TypePackExplicit and tmLists[rpd.y] >= 1 then
						tmFnRetTy[d.y] = tmLists[rpd.y + 1]
					end
				end
			end
		end
		tmVisitExpr(d.z)
	elseif k == StatForIn then
		local vList, eList = d.y, d.z
		tmVisitList(eList)
		local vc, ec = tmLists[vList], tmLists[eList]
		if vc == 2 and ec == 1 then
			local v0, idxId, isIpairs = tmLists[eList + 1], 0, false
			local vd = tmNodes[v0]
			if vd.x == ExprCall or vd.x == ExprTableCall then
				local argsL = vd.z
				if tmLists[argsL] == 1 and tmNodes[vd.y].x == ExprGlobal then
					local fnSym = tmNodes[vd.y].y
					if
						(tmGlobals[fnSym] or GS_DEFAULT) == GS_DEFAULT
						and (fnSym == tmIpairsSym or fnSym == tmPairsSym)
					then
						idxId, isIpairs = tmTryIdx(tmLists[argsL + 1]), fnSym == tmIpairsSym
					end
				end
			else
				idxId = tmTryIdx(v0)
			end
			if idxId ~= 0 then
				local idxd = tmNodes[idxId]
				tmRecTy(tmResLoc, tmLocTypes, tmLists[vList + 1], if isIpairs then BI_NUM else idxd.y, false)
				tmRecTy(tmResLoc, tmLocTypes, tmLists[vList + 2], idxd.z, false)
			end
		end
		if vc > 0 and tmHasAnn then
			for i = 1, vc do
				local vid = tmLists[vList + i]
				if tmLAnn[vid] ~= 0 then
					tmRecTy(tmResLoc, tmLocTypes, vid, tmLAnn[vid], false)
				end
			end
		end
		tmVisitStat(tmNodes[nodeId + 1].x)
	elseif k == StatRepeat then
		local top = if tmHasAliases then tmPushAliases(d.z) else 0
		local bl = tmNodes[d.z].y
		local bc = tmLists[bl]
		for i = bl + 1, bl + bc do
			tmVisitStat(tmLists[i])
		end
		tmVisitExpr(d.y)
		if tmHasAliases then
			tmPopAliases(top)
		end
	elseif k == StatClass then
		local cls = tmTree.classes[d.y]
		if cls.declModifier == 0 then
			tmVisitExpr(cls.exprName)
		end
		walkChildren(tmTree, nodeId, k, tmVisitExpr, tmVisitStat)
	else
		walkChildren(tmTree, nodeId, k, tmVisitExpr, tmVisitStat)
	end
end

local function clearTmRefs()
	local n: any = nil
	tmTree, tmNodes, tmLists, tmStrings, tmLAnn, tmFuncRecs, tmAliases = n, n, n, n, n, n, n
	tmFnTypes, tmLocTypes, tmExprTypes, tmResLoc, tmResExpr, tmBuiltins, tmGlobals = n, n, n, n, n, n, n
	tmBc, tmKnownLibs, tmCb, tmHostVec, tmUdTypes = n, nil, nil, nil, n
	tmTypeAliases, tmAliasNames, tmAliasPrevs, tmBcMemo, tmFnRetTy, tmSeen = n, n, n, n, n, n
	tmWorkTy, tmWorkAlias, tmWorkMemo = n, n, n
end

local function saveTmState(): { any }
	return {
		tmTree,
		tmNodes,
		tmLists,
		tmStrings,
		tmLAnn,
		tmFuncRecs,
		tmAliases,
		tmFnTypes,
		tmLocTypes,
		tmExprTypes,
		tmResLoc,
		tmResExpr,
		tmBuiltins,
		tmGlobals,
		tmBc,
		tmKnownLibs,
		tmCb,
		tmHostVec,
		tmUdTypes,
		tmHasAnn,
		tmHasAliases,
		tmAliasDepth,
		tmWorkTop,
		tmVecSym,
		tmZeroSym,
		tmOneSym,
		tmIpairsSym,
		tmPairsSym,
		tmCX,
		tmCY,
		tmCZ,
		tmCXU,
		tmCYU,
		tmCZU,
		tmTypeAliases,
		tmAliasNames,
		tmAliasPrevs,
		tmBcMemo,
		tmFnRetTy,
		tmSeen,
		tmWorkTy,
		tmWorkAlias,
		tmWorkMemo,
	}
end

local function restoreTmState(s: { any })
	tmTree, tmNodes, tmLists, tmStrings, tmLAnn, tmFuncRecs, tmAliases = s[1], s[2], s[3], s[4], s[5], s[6], s[7]
	tmFnTypes, tmLocTypes, tmExprTypes, tmResLoc, tmResExpr, tmBuiltins, tmGlobals =
		s[8], s[9], s[10], s[11], s[12], s[13], s[14]
	tmBc, tmKnownLibs, tmCb, tmHostVec, tmUdTypes = s[15], s[16], s[17], s[18], s[19]
	tmHasAnn, tmHasAliases, tmAliasDepth, tmWorkTop = s[20], s[21], s[22], s[23]
	tmVecSym, tmZeroSym, tmOneSym, tmIpairsSym, tmPairsSym = s[24], s[25], s[26], s[27], s[28]
	tmCX, tmCY, tmCZ, tmCXU, tmCYU, tmCZU = s[29], s[30], s[31], s[32], s[33], s[34]
	tmTypeAliases, tmAliasNames, tmAliasPrevs, tmBcMemo, tmFnRetTy, tmSeen = s[35], s[36], s[37], s[38], s[39], s[40]
	tmWorkTy, tmWorkAlias, tmWorkMemo = s[41], s[42], s[43]
end

local function buildTypeMap(ctx: any, knownLibs: { [number]: boolean }?)
	local saved: { any }? = if tmActive then saveTmState() else nil
	tmActive = true
	local tree: CompileTree = ctx.tree
	tmTree = tree
	tmNodes, tmLists, tmStrings, tmLAnn = tree.nodes, tree.lists, tree.strings, tree.localAnn
	tmFuncRecs, tmAliases = tree.functions, tree.aliases
	tmFnTypes, tmLocTypes, tmExprTypes = ctx.functionTypes, ctx.localTypes, ctx.exprTypes
	tmBuiltins, tmGlobals, tmBc = ctx.builtins, ctx.globals, ctx.bytecode
	tmKnownLibs, tmCb, tmHostVec, tmUdTypes =
		knownLibs, ctx.opts.libraryMemberTypeCb, ctx.opts.vectorType, ctx.userdataTypes
	local hasAnn = tree.hasRuntimeAnnotations == true
	local hasAliases = hasAnn and (if ctx.hasTypeAliases == nil then true else ctx.hasTypeAliases)
	tmHasAnn, tmHasAliases, tmAliasDepth, tmWorkTop = hasAnn, hasAliases, 0, 0
	local sym = tree.stringByName
	tmVecSym, tmZeroSym, tmOneSym, tmIpairsSym, tmPairsSym =
		sym["vector"], sym["zero"], sym["one"], sym["ipairs"], sym["pairs"]
	tmCX, tmCY, tmCZ, tmCXU, tmCYU, tmCZU = sym["x"], sym["y"], sym["z"], sym["X"], sym["Y"], sym["Z"]
	local rl = ctx.tmResLoc
	if rl == nil then
		rl = table.create(math.max(tree.localCount, 32))
		ctx.tmResLoc = rl
	end
	local re = ctx.tmResExpr
	if re == nil then
		re = table.create(math.max(tree.nodeCount, 64))
		ctx.tmResExpr = re
	end
	tmResLoc, tmResExpr = rl, re
	if hasAnn then
		tmBcMemo = getCtxTbl(ctx, "tmBcMemo")
		tmFnRetTy = getCtxTbl(ctx, "tmFnRetTy")
		tmSeen = getCtxTbl(ctx, "tmSeen")
		tmWorkTy = getCtxTbl(ctx, "tmWorkTy")
		tmWorkAlias = getCtxTbl(ctx, "tmWorkAlias")
		tmWorkMemo = getCtxTbl(ctx, "tmWorkMemo")
		if hasAliases then
			tmTypeAliases = getCtxTbl(ctx, "tmTypeAliases")
			tmAliasNames = getCtxTbl(ctx, "tmAliasNames")
			tmAliasPrevs = getCtxTbl(ctx, "tmAliasPrevs")
		end
	end

	local rootId = ctx.rootId
	local rootD = tmNodes[rootId]
	local ok, err: any = true, nil
	if rootD then
		if tmCb ~= nil then
			ok, err = pcall(if rootD.x == ExprFunction then tmVisitExpr else tmVisitStat, rootId)
		elseif rootD.x == ExprFunction then
			tmVisitExpr(rootId)
		else
			tmVisitStat(rootId)
		end
	end
	if saved ~= nil then
		restoreTmState(saved)
	else
		tmActive = false
		clearTmRefs()
	end
	if not ok then
		error(err, 0)
	end
end

-- Cost model (un-aliased bit32.* for native FASTCALL)
const K_LITERAL = 0xff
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

local mcTree: CompileTree = nil :: any
local mcNodes: { vector } = nil :: any
local mcLists: { number } = nil :: any
local mcBuiltins: any = nil
local mcCT: any = nil
local mcCV: any = nil
local mcHasBi = false
local mcHasConst = false
local mcFConstFix = false
local mcFIife = false
local mcTermCache: any = nil
local mcVarMasks: { [number]: number } = {}
local mcHasParams = false
local mcResLo = 0
local mcResHi = 0

local mcVisitStat: (number) -> ()
local function mcAccRes(lo: number, hi: number, _: number?)
	mcResLo, mcResHi = addCost(mcHasParams, mcResLo, lo), addHi(mcResHi, hi)
end

local function mcModelExpr(nodeId: number): (number, number, number)
	if mcHasConst then
		local ct = mcCT[nodeId]
		if ct ~= nil and (not mcFConstFix or ct ~= CT_Unk) then
			return 0, 0, K_LITERAL
		end
	end
	local d = mcNodes[nodeId]
	if not d then
		return 0, 0, 0
	end
	local k = d.x
	if k <= ExprVarargs then
		if k == ExprLocal then
			return 0, 0, mcVarMasks[d.y] or 0
		elseif k >= ExprConstantNil and k <= ExprConstantString then
			return 0, 0, K_LITERAL
		elseif k == ExprGlobal then
			return 1, 0, 0
		elseif k == ExprGroup then
			return mcModelExpr(d.y)
		end
		return if k == ExprVarargs then 3 else 0, 0, 0
	end
	local hp = mcHasParams
	if k >= ExprBinaryAdd and k <= ExprBinaryOr then
		local lLo, lHi, lM = mcModelExpr(d.y)
		local rLo, rHi, rM = mcModelExpr(d.z)
		local mask, oLo, oHi = bit32.band(lM, rM), addCost(hp, lLo, rLo), addHi(lHi, rHi)
		if mask ~= K_LITERAL then
			oLo = addCost(hp, oLo, EXTRA_LO[mask + 1])
			if mask >= 16 then
				oHi = addHi(oHi, EXTRA_HI[mask + 1])
			end
		end
		return oLo, oHi, mask
	elseif k == ExprIndexName then
		local inner = d.y
		if mcNodes[inner].x == ExprLocal then
			local ct = if mcHasConst then mcCT[inner] else nil
			if ct == nil or (mcFConstFix and ct == CT_Unk) then
				return 1, 0, 0
			end
		end
		local eLo, eHi = mcModelExpr(inner)
		return addCost(hp, eLo, 1), eHi, 0
	elseif k == ExprCall or k == ExprMethodCall or k == ExprTableCall then
		local bfid = if mcHasBi then mcBuiltins[nodeId] else nil
		local isBi = bfid ~= nil and bfid ~= 0
		local argsL = d.z
		local ac = mcLists[argsL]
		local biShort, cLo: number, cHi: number = isBi and ac <= 3, if isBi then 2 else 3, 0
		if not isBi then
			local fLo, fHi = mcModelExpr(d.y)
			cLo, cHi = addPair(hp, cLo, cHi, fLo, fHi)
		end
		for i = argsL + 1, argsL + ac do
			local aLo, aHi = mcModelExpr(mcLists[i])
			if aLo == 0 and aHi == 0 and not biShort then
				cLo = addCost(hp, cLo, 1)
			else
				cLo, cHi = addPair(hp, cLo, cHi, aLo, aHi)
			end
		end
		if mcFIife then
			local fnId = CompilerFolding.unwrapExprOfType(mcTree, d.y, ExprFunction)
			if fnId ~= 0 then
				local svM, svP, svL, svH = mcVarMasks, mcHasParams, mcResLo, mcResHi
				mcVarMasks, mcHasParams, mcResLo, mcResHi = {}, false, 0, 0
				mcVisitStat(mcNodes[fnId].y)
				local iLo, iHi = mcResLo, mcResHi
				mcVarMasks, mcHasParams, mcResLo, mcResHi = svM, svP, svL, svH
				cLo, cHi = addPair(hp, cLo, cHi, iLo, iHi)
			end
		end
		return cLo, cHi, 0
	elseif k == ExprIndexExpr then
		local eLo, eHi = mcModelExpr(d.y)
		local iLo, iHi = mcModelExpr(d.z)
		return addCost(hp, addCost(hp, eLo, iLo), 1), addHi(eHi, iHi), 0
	elseif k == ExprTable then
		local cLo: number, cHi: number = 10, 0
		local lid = d.y
		local n = mcLists[lid]
		for i = 0, n - 1 do
			local base = lid + i * 3
			local key = mcLists[base + 2]
			if key ~= 0 then
				local kLo, kHi = mcModelExpr(key)
				cLo, cHi = addPair(hp, cLo, cHi, kLo, kHi)
			end
			local vLo, vHi = mcModelExpr(mcLists[base + 3])
			cLo, cHi = addPair(hp, cLo, cHi, addCost(hp, vLo, 1), vHi)
		end
		return cLo, cHi, 0
	elseif k >= ExprUnaryNot and k <= ExprUnaryLen then
		local eLo, eHi, eM = mcModelExpr(d.y)
		if eM == K_LITERAL then
			return eLo, eHi, K_LITERAL
		end
		return addCost(hp, eLo, EXTRA_LO[eM + 1]), if eM >= 16 then addHi(eHi, EXTRA_HI[eM + 1]) else eHi, eM
	elseif k == ExprFunction then
		return 10, 0, 0
	elseif k == ExprTypeAssertion or k == ExprInstantiate then
		return mcModelExpr(d.y)
	elseif k == ExprIfElse then
		local d2 = mcNodes[nodeId + 1]
		local cLo, cHi, cM = mcModelExpr(d.y)
		local cl = d2.y
		if cl ~= 0 and cM ~= 0 then
			mcVarMasks[cl] = cM
		end
		local tLo, tHi = mcModelExpr(d.z)
		local fLo, fHi = mcModelExpr(d2.x)
		return addCost(hp, addCost(hp, cLo, tLo), addCost(hp, fLo, 2)), addHi(addHi(cHi, tHi), fHi), 0
	elseif k == ExprInterpString then
		local cLo: number, cHi: number = 3, 0
		local el = d.z
		local n = mcLists[el]
		for i = el + 1, el + n do
			local sLo, sHi = mcModelExpr(mcLists[i])
			cLo, cHi = addPair(hp, cLo, cHi, sLo, sHi)
		end
		return cLo, cHi, 0
	end
	return 0, 0, 0
end

local function mcLoopCost(bodyId: number, iterLo: number, iterHi: number, factor: number)
	local svLo, svHi, hp = mcResLo, mcResHi, mcHasParams
	mcResLo, mcResHi = 0, 0
	mcVisitStat(bodyId)
	local sumLo, sumHi = addCost(hp, mcResLo, iterLo), addHi(mcResHi, iterHi)
	local bodyLo = if sumLo == 0
		then 0
		elseif not hp then math.min(0x7f, sumLo * math.min(factor, 127))
		else pMul32(sumLo, factor)
	mcResLo, mcResHi = addCost(hp, svLo, bodyLo), if sumHi ~= 0 then addHi(svHi, pMul32(sumHi, factor)) else svHi
end
local function mcAccExpr(id: number)
	if id ~= 0 then
		mcAccRes(mcModelExpr(id))
	end
end
local function mcAccList(listId: number)
	local n = mcLists[listId]
	for i = listId + 1, listId + n do
		mcAccRes(mcModelExpr(mcLists[i]))
	end
end

function mcVisitStat(nodeId: number)
	local hp = mcHasParams
	if nodeId == 0 or (not hp and mcResLo == 0x7f) or (mcResLo == 0x7f7f7f7f and mcResHi == 0x7f7f7f7f) then
		return
	end
	local d = mcNodes[nodeId]
	if not d then
		return
	end
	local k = d.x
	if k == StatBreak or k == StatContinue then
		mcResLo = addCost(hp, mcResLo, 1)
		return
	end
	if k == StatBlock then
		local bl = d.y
		local n = mcLists[bl]
		for i = 1, n do
			if (not hp and mcResLo == 0x7f) or (mcResLo == 0x7f7f7f7f and mcResHi == 0x7f7f7f7f) then
				break
			end
			local sid = mcLists[bl + i]
			mcVisitStat(sid)
			if
				i < n
				and TERM_K[mcNodes[sid].x]
				and CompilerFolding.alwaysTerminates(mcTree, mcCT, mcCV, sid, mcTermCache)
			then
				break
			end
		end
	elseif k == StatLocal then
		local vList, eList = d.y, d.z
		local ec, vc = mcLists[eList], mcLists[vList]
		for i = 1, ec do
			local lo, hi, mask = mcModelExpr(mcLists[eList + i])
			if mask ~= 0 and i <= vc then
				mcVarMasks[mcLists[vList + i]] = mask
			end
			mcAccRes(lo, hi)
		end
	elseif k == StatIf then
		local d2 = mcNodes[nodeId + 1]
		local cid = d.y
		local cl = d2.y
		if cl ~= 0 then
			local _, _, m = mcModelExpr(cid)
			if m ~= 0 then
				mcVarMasks[cl] = m
			end
		end
		if mcHasConst then
			local ct = mcCT[cid]
			if ct ~= nil and ct ~= CT_Unk then
				local br = if ct == CT_Nil or (ct == CT_Bool and mcCV[cid] == false) then d2.x else d.z
				mcVisitStat(br)
				return
			end
		end
		local cLo, cHi = mcModelExpr(cid)
		local eb = d2.x
		mcAccRes(addCost(hp, cLo, if eb ~= 0 and mcNodes[eb].x ~= StatIf then 2 else 1), cHi)
		mcVisitStat(d.z)
		if eb ~= 0 then
			mcVisitStat(eb)
		end
	elseif k == StatAssign then
		local vList, eList = d.y, d.z
		local vc, ec = mcLists[vList], mcLists[eList]
		for i = 1, vc do
			local vd = mcNodes[mcLists[vList + i]]
			if vd.x == ExprLocal and mcVarMasks[vd.y] ~= nil then
				mcVarMasks[vd.y] = 0
			end
		end
		local mx = if vc > ec then vc else ec
		for i = 1, mx do
			local acLo: number, acHi: number = 0, 0
			if i <= vc then
				acLo, acHi = mcModelExpr(mcLists[vList + i])
			end
			if i <= ec then
				local eLo, eHi = mcModelExpr(mcLists[eList + i])
				acLo, acHi = addPair(hp, acLo, acHi, eLo, eHi)
			end
			if bit32.band(acLo, 0x7f) == 0 then
				mcResLo = addCost(hp, mcResLo, 1)
			else
				mcAccRes(acLo, acHi)
			end
		end
	elseif k == StatExpr or k == StatTypeFunction then
		mcAccExpr(d.y)
	elseif k == StatLocalFunction then
		mcAccExpr(d.z)
	elseif k == StatReturn then
		mcAccList(d.y)
	elseif k >= StatCompoundAdd and k <= StatCompoundConcat then
		local vd = mcNodes[d.y]
		local isLoc = vd.x == ExprLocal
		if isLoc and mcVarMasks[vd.y] ~= nil then
			mcVarMasks[vd.y] = 0
		end
		local vLo, vHi = mcModelExpr(d.y)
		local eLo, eHi = mcModelExpr(d.z)
		mcAccRes(addCost(hp, addCost(hp, if isLoc then 1 else 2, vLo), eLo), addHi(vHi, eHi))
	elseif k == StatFor then
		local d2 = mcNodes[nodeId + 1]
		local fromId, toId, stepId, bodyId = d.z, d2.x, d2.y, d2.z
		mcAccExpr(fromId)
		mcAccExpr(toId)
		mcAccExpr(stepId)
		local tc = -1
		if mcCT[fromId] == CT_Num and mcCT[toId] == CT_Num and (stepId == 0 or mcCT[stepId] == CT_Num) then
			tc = getTripCount(mcCV[fromId], mcCV[toId], if stepId ~= 0 then mcCV[stepId] else 1)
		end
		mcLoopCost(bodyId, 1, 0, if tc < 0 then 3 else tc)
	elseif k == StatFunction then
		mcAccExpr(d.y)
		mcAccExpr(d.z)
	elseif k == StatForIn then
		mcAccList(d.z)
		mcLoopCost(mcNodes[nodeId + 1].x, 1, 0, 3)
	elseif k == StatWhile or k == StatRepeat then
		local cLo, cHi, cM = mcModelExpr(d.y)
		if k == StatWhile then
			local cl = mcNodes[nodeId + 1].x
			if cl ~= 0 and cM ~= 0 then
				mcVarMasks[cl] = cM
			end
		end
		mcLoopCost(d.z, cLo, cHi, 3)
	elseif k == StatClass then
		local cls = mcTree.classes[d.y]
		if cls.declModifier == 0 then
			mcAccExpr(cls.exprName)
		end
		walkChildren(mcTree, nodeId, k, mcAccExpr, mcVisitStat)
	end
end

local function modelCost(
	ctx: any,
	rootId: number,
	varsListId: number,
	singleVarId: number,
	termCache: any?
): (number, number)
	local tree: CompileTree = ctx.tree
	mcTree, mcNodes, mcLists = tree, tree.nodes, tree.lists
	mcBuiltins, mcCT, mcCV, mcTermCache = ctx.builtins, ctx.constTypes, ctx.constVals, termCache
	mcHasBi, mcHasConst = ctx.hasBuiltins == true or ctx.inlineBuiltinTop > 0, ctx.foldedOnce == true
	mcFConstFix = ctx.flags ~= nil and ctx.flags.LuauCompileConstantRecordFix == true
	mcFIife = ctx.flags ~= nil and ctx.flags.LuauCompileConstantModelIife == true
	table.clear(mcVarMasks)
	mcHasParams, mcResLo, mcResHi = false, 0, 0
	if varsListId > 1 then
		local vc = mcLists[varsListId]
		if vc > 0 then
			mcHasParams = true
			local lim = if vc < 7 then vc else 7
			for i = 1, lim do
				mcVarMasks[mcLists[varsListId + i]] = bit32.lshift(1, i)
			end
		end
	elseif singleVarId ~= 0 then
		mcHasParams, mcVarMasks[singleVarId] = true, 2
	end
	mcVisitStat(rootId)
	local lo, hi = mcResLo, mcResHi
	mcTree, mcNodes, mcLists, mcBuiltins, mcCT, mcCV, mcTermCache =
		nil :: any, nil :: any, nil :: any, nil, nil, nil, nil
	return lo, hi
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
