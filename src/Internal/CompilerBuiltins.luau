--!strict
--!optimize 2
--!native
-- Luau 0.750 Builtins resolution, AST analysis, and shared AST walker.
-- Upstream Luau is MIT licensed; see ../LICENSE.md and ../UPSTREAM.json.
local BytecodeDefs = require("./BytecodeDefs")
local CompileSyntax = require("./CompileSyntax")

type CompileTree = CompileSyntax.CompileTree
local Builtins = BytecodeDefs.Builtins
local B = Builtins :: { [string]: number }
local ConstantType =
	table.freeze({ Unknown = 0, Nil = 1, Boolean = 2, Number = 3, Vectorf = 5, Vectord = 6, String = 7, Table = 8 })
local GlobalState = table.freeze({ Default = 0, Mutable = 1, Written = 2 })
local Flag_NoneSafe, f32Buf = 1, buffer.create(16)

const ExprGroup = 1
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
const ExprBinaryOr = 38
const StatBlock = 39
const StatIf = 40
const StatWhile = 41
const StatRepeat = 42
const StatReturn = 45
const StatExpr = 46
const StatLocal = 47
const StatFor = 48
const StatForIn = 49
const StatAssign = 50
const StatFunction = 51
const StatLocalFunction = 52
const StatTypeFunction = 54
const StatCompoundAdd = 55
const StatCompoundConcat = 62
const StatClass = 63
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
	tree: CompileTree,
	globals: { [number]: number },
	vars: any
): (string?, string?)
	local nodes, strings, vw, vi, cur = tree.nodes, tree.strings, vars.written, vars.init, nodeId
	while true do
		local d = nodes[cur]
		local k = d.x
		if k == ExprLocal then
			local lid = d.y
			local initId = if not vw[lid] then vi[lid] else nil
			if initId and initId ~= 0 then
				cur = initId
				continue
			end
		elseif k == ExprIndexName then
			local eid, objSym = d.y, 0
			local ed = nodes[eid]
			local ek = ed.x
			if ek == ExprLocal then
				local lid = ed.y
				local initId = if not vw[lid] then vi[lid] else nil
				if initId and initId ~= 0 then
					local id = nodes[initId]
					local ik = id.x
					if ik == ExprGlobal then
						objSym = id.y
					elseif ik == ExprBinaryOr then
						local ld = nodes[id.y]
						if ld.x == ExprGlobal then
							objSym = ld.y
						end
					end
				end
			elseif ek == ExprGlobal then
				objSym = ed.y
			end
			if objSym ~= 0 and (globals[objSym] or 0) == 0 then
				return strings[objSym], strings[d.z]
			end
		elseif k == ExprGlobal and (globals[d.y] or 0) == 0 then
			return nil, strings[d.y]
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
		id = (if flags and flags.LuauBufferVectorFastcalls then BUFFER_VEC_BI[bMethod] else nil)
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
	local symMap, dis: DisabledBuiltins? = if arena then (arena.stringByName or arena.symbolMap) else nil, nil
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
local function walkList(lists: { number }, lid: number, cb: (number) -> ())
	local c = lists[lid]
	for i = lid + 1, lid + c do
		cb(lists[i])
	end
end

local function walkChildren(tree: CompileTree, id: number, k: number, onExpr: (number) -> (), onStat: (number) -> ())
	local nodes, lists = tree.nodes, tree.lists
	local d = nodes[id]
	local a, b = d.y, d.z
	if k == StatBlock then
		walkList(lists, a, onStat)
	elseif k == ExprCall or k == ExprMethodCall or k == ExprTableCall then
		onExpr(a)
		walkList(lists, b, onExpr)
	elseif k >= ExprBinaryAdd and k <= ExprBinaryOr then
		onExpr(a)
		onExpr(b)
	elseif
		k == ExprGroup
		or k == ExprIndexName
		or k == ExprTypeAssertion
		or k == ExprInstantiate
		or (k >= ExprUnaryNot and k <= ExprUnaryLen)
		or k == StatExpr
	then
		onExpr(a)
	elseif k == ExprIndexExpr or (k >= StatCompoundAdd and k <= StatCompoundConcat) or k == StatFunction then
		onExpr(a)
		onExpr(b)
	elseif k == ExprFunction then
		onStat(a)
	elseif k == ExprIfElse then
		onExpr(a)
		onExpr(b)
		onExpr(nodes[id + 1].x)
	elseif k == ExprInterpString then
		walkList(lists, b, onExpr)
	elseif k == StatIf then
		onExpr(a)
		onStat(b)
		local eb = nodes[id + 1].x
		if eb ~= 0 then
			onStat(eb)
		end
	elseif k == StatWhile then
		onExpr(a)
		onStat(b)
	elseif k == StatRepeat then
		onStat(b)
		onExpr(a)
	elseif k == StatReturn then
		walkList(lists, a, onExpr)
	elseif k == StatLocal then
		walkList(lists, b, onExpr)
	elseif k == StatFor then
		local d2 = nodes[id + 1]
		onExpr(b)
		onExpr(d2.x)
		if d2.y ~= 0 then
			onExpr(d2.y)
		end
		onStat(d2.z)
	elseif k == StatForIn then
		walkList(lists, b, onExpr)
		onStat(nodes[id + 1].x)
	elseif k == StatAssign then
		walkList(lists, a, onExpr)
		walkList(lists, b, onExpr)
	elseif k == StatLocalFunction then
		onExpr(b)
	elseif k == StatTypeFunction then
		onExpr(a)
	elseif k == StatClass then
		local cls = tree.classes[a]
		if cls.super ~= 0 then
			onExpr(cls.super)
		end
		for _, m in cls.members do
			if m.isMethod and m.func ~= 0 then
				onExpr(m.func)
			end
		end
	end
end

local function walkAst(tree: CompileTree, rootId: number, onNode: (number, number) -> boolean?): boolean
	local nodes, lists, stopped = tree.nodes, tree.lists, false
	local visit: (number) -> ()
	function visit(nodeId: number)
		if nodeId == 0 or stopped then
			return
		end
		local d = nodes[nodeId]
		if not d then
			return
		end
		local k = d.x
		local res = onNode(nodeId, k)
		if res ~= nil then
			stopped = res
			return
		end
		if k == ExprTable then
			local lid = d.y
			local c = lists[lid]
			for i = 0, c - 1 do
				local base = lid + i * 3
				local key = lists[base + 2]
				if key ~= 0 then
					visit(key)
				end
				visit(lists[base + 3])
				if stopped then
					return
				end
			end
		else
			walkChildren(tree, nodeId, k, visit, visit)
		end
	end
	visit(rootId)
	return stopped
end

local function analyzeCallBuiltin(ctx: any, nodeId: number, d: vector)
	if d.x == ExprMethodCall then
		return
	end
	local tree: CompileTree = ctx.tree
	local bObj, bMethod = getBuiltin(d.y, tree, ctx.globals, ctx.variables)
	if not bMethod then
		return
	end
	local bfid, dis = lookupBuiltinId(bObj, bMethod, ctx.options, ctx.flags), ctx.disabledById
	if dis == nil then
		local opts = ctx.options
		dis = if opts and opts.disabledBuiltins
			then buildDisabledSet(opts.disabledBuiltins, tree, ctx.globals, opts, ctx.flags) or false
			else false
		ctx.disabledById = dis
	end
	if bfid > 0 and dis and isBuiltinDisabled(dis :: DisabledBuiltins, bObj, bMethod, bfid) then
		bfid = 0
	end
	if bfid == Builtins.LBF_SELECT_VARARG then
		local a = d.z
		local lists = tree.lists
		if lists[a] ~= 2 or tree.nodes[lists[a + 2]].x ~= ExprVarargs then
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
	tree: CompileTree,
	flags: any
)
	local dis = if options and options.disabledBuiltins
		then buildDisabledSet(options.disabledBuiltins, tree, globals, options, flags) or false
		else false
	local ctx = {
		builtins = builtins,
		globals = globals,
		variables = variables,
		options = options,
		tree = tree,
		flags = flags,
		disabledById = dis,
	}
	local nodes = tree.nodes
	walkAst(tree, rootId, function(id, k)
		if k == ExprCall or k == ExprTableCall then
			analyzeCallBuiltin(ctx, id, nodes[id])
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
