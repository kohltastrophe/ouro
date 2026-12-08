--!strict
--!optimize 2
--!native
-- Luau 0.749 Builtins resolution, AST analysis, and shared AST walker.
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local Arena = require("./Arena")
local BytecodeDefs = require("./BytecodeDefs")

local K, Builtins = Arena.Kinds, BytecodeDefs.Builtins
local B = Builtins :: { [string]: number }
local ConstantType =
	table.freeze({ Unknown = 0, Nil = 1, Boolean = 2, Number = 3, Vectorf = 5, Vectord = 6, String = 7, Table = 8 })
local GlobalState = table.freeze({ Default = 0, Mutable = 1, Written = 2 })
local Flag_NoneSafe, f32Buf = 1, buffer.create(16)
local K_Loc, K_IdxN, K_Global = K.AstExprLocal, K.AstExprIndexName, K.AstExprGlobal
export type TableConstVal = { types: { [string]: number }, vals: { [string]: any }, fromLibrary: boolean }
export type BuiltinInfo = { params: number, results: number, flags: number }
export type DisabledBuiltins = {
	all: boolean,
	libs: { [string]: boolean },
	exact: { [string]: boolean },
	ids: { [number]: boolean },
}
local function roundf(v: number): number
	buffer.writef32(f32Buf, 0, v)
	return buffer.readf32(f32Buf, 0)
end
local function fromCompileConstantRaw(c: any, vecDbl: boolean?): (number, any)
	if c == nil then
		return ConstantType.Unknown, nil
	end
	local t, val = c.type, c.value
	if t == "nil" then
		return ConstantType.Nil, false
	elseif t == "boolean" then
		return ConstantType.Boolean, val == true
	elseif t == "number" and type(val) == "number" then
		return ConstantType.Number, val
	elseif t == "string" and type(val) == "string" then
		return ConstantType.String, val
	elseif (t == "vectorf" or t == "vectord") and type(val) == "table" then
		local x, y, z, w = val[1] or 0, val[2] or 0, val[3] or 0, val[4] or 0
		if if t == "vectorf" then vecDbl == true else vecDbl ~= false then
			return ConstantType.Vectord, { x, y, z, w }
		end
		return ConstantType.Vectorf, { roundf(x), roundf(y), roundf(z), roundf(w) }
	elseif t == "table" and type(val) == "table" then
		local outT: { [string]: number }, outV: { [string]: any } = {}, {}
		for k, v in val do
			if type(k) == "string" then
				local ct, cv = fromCompileConstantRaw(v, vecDbl)
				if ct ~= ConstantType.Unknown then
					outT[k], outV[k] = ct, cv
				end
			end
		end
		local tbl: TableConstVal = { types = outT, vals = outV, fromLibrary = true }
		return ConstantType.Table, tbl
	end
	return ConstantType.Unknown, nil
end

local function getBuiltin(
	nodeId: number,
	arena: Arena.ArenaImpl,
	globals: { [number]: number },
	vars: any
): (string?, string?)
	local nodes, kinds, symbols, vw, vi, cur = arena.nodes, arena.kinds, arena.symbols, vars.written, vars.init, nodeId
	while true do
		local k = kinds[cur]
		if k == K_Loc then
			local lid = nodes[cur]["local"]
			local initId = if not vw[lid] then vi[lid] else nil
			if initId and initId ~= 0 then
				cur = initId
				continue
			end
		elseif k == K_IdxN then
			local n = nodes[cur]
			local eid, obj: any = n.expr, nil
			local ek = kinds[eid]
			if ek == K_Loc then
				local lid = nodes[eid]["local"]
				local initId = if not vw[lid] then vi[lid] else nil
				if initId and initId ~= 0 then
					local ik, ino = kinds[initId], nodes[initId]
					if ik == K_Global then
						obj = ino
					elseif ik == K.AstExprBinary and ino.op == "Or" and kinds[ino.left] == K_Global then
						obj = nodes[ino.left]
					end
				end
			elseif ek == K_Global then
				obj = nodes[eid]
			end
			if obj and (globals[obj.name] or 0) == 0 then
				return symbols[obj.name], symbols[n.index]
			end
		elseif k == K_Global and (globals[nodes[cur].name] or 0) == 0 then
			return nil, symbols[nodes[cur].name]
		end
		return nil, nil
	end
end
local function buildMap(prefix: string, names: string, extra: { [string]: number }?): { [string]: number }
	local out: { [string]: number } = if extra then table.clone(extra) else {}
	for name in string.gmatch(names, "%S+") do
		out[name] = B[prefix .. string.upper(name)]
	end
	return table.freeze(out)
end
local S_GLB = "assert type typeof rawset rawget rawequal rawlen getmetatable setmetatable tonumber tostring"
local S_BUF =
	"readi8 readu8 writeu8 readi16 readu16 writeu16 readi32 readu32 writeu32 readf32 writef32 readf64 writef64"
local S_BVEC = "readvectorf32x2 readvectorf32x3 readvectorf32x4 writevectorf32x2 writevectorf32x3 writevectorf32x4"
local S_MATH =
	"abs acos asin atan2 atan ceil cosh cos deg exp floor fmod frexp ldexp log10 log max min modf pow rad sinh sin sqrt tanh tan clamp sign round lerp isnan isinf isfinite"
local S_BIT = "arshift band bnot bor bxor btest extract lrotate lshift replace rrotate rshift countlz countrz byteswap"
local S_VEC = "magnitude normalize cross dot floor ceil abs sign clamp min max lerp"
local GLOBAL_BI = buildMap("LBF_", S_GLB, { unpack = Builtins.LBF_TABLE_UNPACK, select = Builtins.LBF_SELECT_VARARG })
local TABLE_BI, TABLE_FLAG_BI = buildMap("LBF_TABLE_", "insert unpack"), buildMap("LBF_TABLE_", "create clear")
local BUF_EX = {
	writei8 = Builtins.LBF_BUFFER_WRITEU8,
	writei16 = Builtins.LBF_BUFFER_WRITEU16,
	writei32 = Builtins.LBF_BUFFER_WRITEU32,
}
local BUFFER_BI, BUFFER_VEC_BI = buildMap("LBF_BUFFER_", S_BUF, BUF_EX), buildMap("LBF_BUFFER_", S_BVEC)
local BI_LIBS: { [string]: { [string]: number } } = table.freeze({
	math = buildMap("LBF_MATH_", S_MATH),
	bit32 = buildMap("LBF_BIT32_", S_BIT),
	string = buildMap("LBF_STRING_", "byte char len sub"),
	table = TABLE_BI,
	vector = buildMap("LBF_VECTOR_", S_VEC, { create = Builtins.LBF_VECTOR }),
} :: { [string]: { [string]: number } })
local function lookupBuiltinId(bObj: string?, bMethod: string, opts: any, flags: any): number
	local id = 0
	if not bObj then
		id = GLOBAL_BI[bMethod] or 0
	elseif bObj == "table" then
		id = (if flags and flags.LuauCompileTableBuiltinsCreateClear then TABLE_FLAG_BI[bMethod] else nil)
			or TABLE_BI[bMethod]
			or 0
	elseif bObj == "buffer" then
		id = (if flags and flags.DebugLuauBufferVectorFastcalls then BUFFER_VEC_BI[bMethod] else nil)
			or BUFFER_BI[bMethod]
			or 0
	elseif BI_LIBS[bObj] then
		id = BI_LIBS[bObj][bMethod] or 0
	end
	if id == 0 and opts and opts.vectorCtor and bMethod == opts.vectorCtor then
		id = if (bObj ~= nil and bObj == opts.vectorLib) or (bObj == nil and not opts.vectorLib)
			then Builtins.LBF_VECTOR
			else 0
	end
	return id
end
local function buildDisabledSet(
	list: { string }?,
	arena: any?,
	globals: { [number]: number }?,
	opts: any?,
	flags: any?
): DisabledBuiltins?
	if not list or #list == 0 then
		return nil
	end
	local symMap, dis: DisabledBuiltins? = if arena then arena.symbolMap else nil, nil
	local function ensure(): DisabledBuiltins
		dis = dis or { all = false, libs = {}, exact = {}, ids = {} }
		return dis :: DisabledBuiltins
	end
	for _, name in list do
		if name == "*" then
			ensure().all = true
			break
		end
		local dot = string.find(name, ".", 1, true)
		local lib: string? = if dot then string.sub(name, 1, dot - 1) else nil
		local meth = if dot then string.sub(name, dot + 1) else name
		local sym = if symMap and globals then symMap[lib or name] else nil
		if sym == nil or ((globals :: { [number]: number })[sym] or 0) == 0 then
			if lib and meth == "*" then
				ensure().libs[lib] = true
			else
				local d = ensure()
				d.exact[(lib or "") .. "\0" .. meth] = true
				local bfid = lookupBuiltinId(lib, meth, opts, flags)
				if bfid > 0 then
					d.ids[bfid] = true
				end
			end
		end
	end
	return dis
end
local function isBuiltinDisabled(dis: DisabledBuiltins?, bObj: string?, bMethod: string?, bfid: number?): boolean
	if dis == nil or bMethod == nil then
		return false
	end
	return dis.all
		or (bfid ~= nil and bfid > 0 and dis.ids[bfid] == true)
		or (bObj ~= nil and dis.libs[bObj] == true)
		or dis.exact[(bObj or "") .. "\0" .. bMethod] == true
end
local WALK_SPEC =
	"AstStatBlock:!body;AstExprCall:func,!args;AstExprGroup:expr;AstExprTypeAssertion:expr;AstExprInstantiate:expr;AstExprUnary:expr;AstExprIndexName:expr;AstStatExpr:expr;AstExprBinary:left,right;AstExprIndexExpr:expr,index;AstExprIfElse:condition,trueExpr,falseExpr;AstExprInterpString:!expressions;AstExprError:!expressions;AstExprFunction:body;AstStatIf:condition,thenbody,elsebody;AstStatWhile:condition,body;AstStatRepeat:body,condition;AstStatReturn:!list;AstStatLocal:!values;AstStatForIn:!values,body;AstStatFor:from,to,step,body;AstStatAssign:!vars,!values;AstStatCompoundAssign:var,value;AstStatFunction:name,func;AstStatLocalFunction:func;AstStatError:!expressions,!statements"
local WALK_NAMES: { [number]: { string } }, WALK_ISLIST: { [number]: { boolean } } = {}, {}
for entry in string.gmatch(WALK_SPEC, "[^;]+") do
	local kName, spec = string.match(entry, "^([^:]+):(.+)$")
	local names: { string }, isList: { boolean } = {}, {}
	for tok in string.gmatch(spec :: string, "[^,]+") do
		local il = string.byte(tok, 1) == 33
		names[#names + 1], isList[#isList + 1] = if il then string.sub(tok, 2) else tok, il
	end
	local kid = Arena.kindIds[kName :: string]
	WALK_NAMES[kid], WALK_ISLIST[kid] = names, isList
end
table.freeze(WALK_NAMES)
table.freeze(WALK_ISLIST)
local function walkChildren(
	arena: Arena.ArenaImpl,
	k: number,
	node: any,
	onExpr: (number) -> (),
	onStat: (number) -> ()
)
	local lf, lc, lv, names = arena.listFirsts, arena.listCounts, arena.listValues, WALK_NAMES[k]
	if names ~= nil then
		local isL = WALK_ISLIST[k]
		for i = 1, #names do
			local nm = names[i]
			local v = node[nm]
			if isL[i] then
				if v and v ~= 0 then
					local cb: (number) -> (), first =
						if nm == "statements" or nm == "body" then onStat else onExpr, lf[v]
					for j = first, first + lc[v] - 1 do
						cb(lv[j])
					end
				end
			elseif v and v ~= 0 then
				local cb: (number) -> () = if nm == "body"
						or nm == "thenbody"
						or nm == "elsebody"
					then onStat
					else onExpr
				cb(v)
			end
		end
	elseif k == K.AstStatClass then
		onExpr(node.super)
		if node.members ~= 0 then
			local first, kinds, nodes = lf[node.members], arena.kinds, arena.nodes
			for i = first, first + lc[node.members] - 1 do
				if kinds[lv[i]] == K.AstClassMethod then
					onExpr(nodes[lv[i]]["function"])
				end
			end
		end
	end
end
local function walkAst(arena: Arena.ArenaImpl, rootId: number, onNode: (number, number, any) -> boolean?): boolean
	local nodes, kinds, lf, lc, lv, stopped =
		arena.nodes, arena.kinds, arena.listFirsts, arena.listCounts, arena.listValues, false
	local visit: (number) -> ()
	function visit(nodeId: number)
		if nodeId == 0 or stopped then
			return
		end
		local k = kinds[nodeId]
		if k == nil then
			return
		end
		local n = nodes[nodeId]
		local res = onNode(nodeId, k, n)
		if res ~= nil then
			stopped = res
			return
		end
		if k == K.AstExprTable then
			if n.items ~= 0 then
				for i = lf[n.items], lf[n.items] + lc[n.items] - 1 do
					local it = lv[i]
					if it.key ~= 0 then
						visit(it.key)
					end
					visit(it.value)
					if stopped then
						return
					end
				end
			end
		else
			walkChildren(arena, k, n, visit, visit)
		end
	end
	visit(rootId)
	return stopped
end
local function analyzeCallBuiltin(ctx: any, nodeId: number, node: any)
	if node.self then
		return
	end
	local bObj, bMethod = getBuiltin(node.func, ctx.arena, ctx.globals, ctx.variables)
	if not bMethod then
		return
	end
	local bfid, dis = lookupBuiltinId(bObj, bMethod, ctx.options, ctx.flags), ctx.disabledById
	if dis == nil then
		local opts = ctx.options
		dis = if opts and opts.disabledBuiltins
			then buildDisabledSet(opts.disabledBuiltins, ctx.arena, ctx.globals, opts, ctx.flags) or false
			else false
		ctx.disabledById = dis
	end
	if bfid > 0 and dis and isBuiltinDisabled(dis :: DisabledBuiltins, bObj, bMethod, bfid) then
		bfid = 0
	end
	if bfid == Builtins.LBF_SELECT_VARARG then
		local a = node.args
		if a == 0 or ctx.listCounts[a] ~= 2 or ctx.kinds[ctx.listValues[ctx.listFirsts[a] + 1]] ~= K.AstExprVarargs then
			bfid = 0
		end
	end
	if bfid > 0 then
		ctx.builtins[nodeId] = bfid
	end
end
local function analyzeBuiltins(
	builtins: { [number]: number },
	globals: { [number]: number },
	variables: any,
	options: any,
	rootId: number,
	arena: Arena.ArenaImpl,
	flags: any
)
	local dis = if options and options.disabledBuiltins
		then buildDisabledSet(options.disabledBuiltins, arena, globals, options, flags) or false
		else false
	local ctx = {
		builtins = builtins,
		globals = globals,
		variables = variables,
		options = options,
		arena = arena,
		flags = flags,
		kinds = arena.kinds,
		listFirsts = arena.listFirsts,
		listCounts = arena.listCounts,
		listValues = arena.listValues,
		disabledById = dis,
	}
	walkAst(arena, rootId, function(id, k, n)
		if k == K.AstExprCall then
			analyzeCallBuiltin(ctx, id, n)
		end
		return nil
	end)
end
local INFO_SPEC =
	"1,1,1:MATH_ABS MATH_ACOS MATH_ASIN MATH_ATAN MATH_CEIL MATH_COSH MATH_COS MATH_DEG MATH_EXP MATH_FLOOR MATH_LOG10 MATH_RAD MATH_SINH MATH_SIN MATH_SQRT MATH_TANH MATH_TAN MATH_SIGN MATH_ROUND MATH_ISNAN MATH_ISINF MATH_ISFINITE BIT32_BNOT BIT32_COUNTLZ BIT32_COUNTRZ BIT32_BYTESWAP STRING_LEN RAWLEN VECTOR_MAGNITUDE VECTOR_NORMALIZE VECTOR_FLOOR VECTOR_CEIL VECTOR_ABS VECTOR_SIGN;1,1,0:TYPE TYPEOF GETMETATABLE TOSTRING;2,1,1:MATH_ATAN2 MATH_FMOD MATH_LDEXP MATH_POW BIT32_ARSHIFT BIT32_LROTATE BIT32_LSHIFT BIT32_RROTATE BIT32_RSHIFT VECTOR_CROSS VECTOR_DOT BUFFER_READI8 BUFFER_READU8 BUFFER_READI16 BUFFER_READU16 BUFFER_READI32 BUFFER_READU32 BUFFER_READF32 BUFFER_READF64 BUFFER_READVECTORF32X2 BUFFER_READVECTORF32X3 BUFFER_READVECTORF32X4;2,1,0:RAWGET RAWEQUAL SETMETATABLE;3,1,1:MATH_CLAMP MATH_LERP BIT32_EXTRACTK VECTOR_CLAMP VECTOR_LERP;3,1,0:RAWSET;3,0,1:BUFFER_WRITEU8 BUFFER_WRITEU16 BUFFER_WRITEU32 BUFFER_WRITEF32 BUFFER_WRITEF64 BUFFER_WRITEVECTORF32X2 BUFFER_WRITEVECTORF32X3 BUFFER_WRITEVECTORF32X4;1,0,0:TABLE_CLEAR;-1,0,0:TABLE_INSERT;1,2,1:MATH_FREXP MATH_MODF;-1,1,0:MATH_LOG BIT32_BAND BIT32_BOR BIT32_BXOR BIT32_BTEST BIT32_EXTRACT BIT32_REPLACE MATH_MAX MATH_MIN STRING_CHAR STRING_SUB TABLE_CREATE VECTOR TONUMBER VECTOR_MIN VECTOR_MAX"
local BUILTIN_INFOS: { [number]: BuiltinInfo } = {}
for p, r, f, names in string.gmatch(INFO_SPEC, "([%-%d]+),(%d+),(%d+):([^;]+)") do
	local info: BuiltinInfo = table.freeze({
		params = tonumber(p) :: number,
		results = tonumber(r) :: number,
		flags = tonumber(f) :: number,
	}) :: any
	for name in string.gmatch(names :: string, "%S+") do
		BUILTIN_INFOS[B["LBF_" .. name]] = info
	end
end
local DEFAULT_INFO: BuiltinInfo = table.freeze({ params = -1, results = -1, flags = 0 }) :: any
local function getBuiltinInfo(bfid: number): BuiltinInfo
	return BUILTIN_INFOS[bfid] or DEFAULT_INFO
end

return table.freeze({
	ConstantType = ConstantType,
	GlobalState = GlobalState,
	Flag_NoneSafe = Flag_NoneSafe,
	fromCompileConstantRaw = fromCompileConstantRaw,
	roundf = roundf,
	getBuiltin = getBuiltin,
	buildDisabledSet = buildDisabledSet,
	isBuiltinDisabled = isBuiltinDisabled,
	analyzeCallBuiltin = analyzeCallBuiltin,
	analyzeBuiltins = analyzeBuiltins,
	getBuiltinInfo = getBuiltinInfo,
	walkChildren = walkChildren,
	walkAst = walkAst,
})
