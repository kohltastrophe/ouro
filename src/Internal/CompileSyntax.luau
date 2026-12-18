--!strict
--!optimize 2
--!native
-- Flat vector-packed syntax tree for Ouro's compile pipeline.
-- Nodes live in `nodes[id] = vector.create(kind, a, b)` and `locations[id] = vector.create(startOff, endOff, line0)`.
-- Zero heap tables per expression, statement, or local binding.

local Arena = require("./Arena")

export type HotComment = {
	header: boolean,
	content: string,
	start: number,
	finish: number,
	line: number,
}

export type FunctionRecord = {
	native: boolean,
	noInline: boolean,
	checked: boolean,
	vararg: boolean,
	self: number,
	args: number,
	generics: number,
	returnAnnotation: number,
	functionDepth: number,
	debugname: number,
	startLine: number,
	endLine: number,
}

export type AliasRecord = {
	name: number,
	generics: number,
	type: number,
	exported: boolean,
}

export type ClassMemberRecord = {
	isMethod: boolean,
	isPrivate: boolean,
	name: number,
	func: number,
	startOff: number,
	endOff: number,
	nameStart: number,
	nameEnd: number,
	line: number,
}

export type ClassRecord = {
	declModifier: number, -- 0=None, 1=Local, 2=Const, 3=Export
	localName: number,
	exprName: number,
	super: number,
	open: boolean,
	members: { ClassMemberRecord },
}

export type CompileTree = {
	nodes: { vector },
	locations: { vector },
	lists: { number },
	strings: { string },
	stringByName: { [string]: number },
	numbers: { number },
	localName: { number },
	localDepth: { number },
	localLoopDepth: { number },
	localShadow: { number },
	localAnn: { number },
	localFlags: { number }, -- bit 0 = isConst, bit 1 = isExported, bit 2 = isArg
	localLoc: { vector },
	functions: { FunctionRecord },
	aliases: { AliasRecord },
	classes: { ClassRecord },
	lineStarts: { number },
	hotcomments: { HotComment },
	source: string,
	nodeCount: number,
	listTop: number,
	stringCount: number,
	numberCount: number,
	localCount: number,
	funcCount: number,
	aliasCount: number,
	classCount: number,
	root: number,
	hasRuntimeAnnotations: boolean,
	hasClasses: boolean,
	hasTypeExports: boolean,
}

-- Node kind constants (1..80). Consumers mirror these as `const` locals for constant folding.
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
const StatTypeFunction = 54
const StatCompoundAdd = 55
const StatCompoundSub = 56
const StatCompoundMul = 57
const StatCompoundDiv = 58
const StatCompoundFloorDiv = 59
const StatCompoundMod = 60
const StatCompoundPow = 61
const StatCompoundConcat = 62
const StatClass = 63
const TypeReference = 64
const TypeTable = 65
const TypeUnion = 66
const TypeGroup = 67
const TypeFunction = 68
const TypeIntersection = 69
const TypeOptional = 70
const TypeSingletonBool = 71
const TypeSingletonString = 72
const TypeTypeof = 73
const TypeIndexer = 74
const TypePackExplicit = 75
const TypePackVariadic = 76
const TypePackGeneric = 77
const ExprError = 78
const StatError = 79
const StatDeclare = 80

const Kinds = table.freeze({
	ExprGroup = ExprGroup,
	ExprConstantNil = ExprConstantNil,
	ExprConstantBool = ExprConstantBool,
	ExprConstantNumber = ExprConstantNumber,
	ExprConstantString = ExprConstantString,
	ExprLocal = ExprLocal,
	ExprGlobal = ExprGlobal,
	ExprVarargs = ExprVarargs,
	ExprCall = ExprCall,
	ExprMethodCall = ExprMethodCall,
	ExprTableCall = ExprTableCall,
	ExprIndexName = ExprIndexName,
	ExprIndexExpr = ExprIndexExpr,
	ExprFunction = ExprFunction,
	ExprTable = ExprTable,
	ExprTypeAssertion = ExprTypeAssertion,
	ExprIfElse = ExprIfElse,
	ExprInterpString = ExprInterpString,
	ExprInstantiate = ExprInstantiate,
	ExprUnaryNot = ExprUnaryNot,
	ExprUnaryMinus = ExprUnaryMinus,
	ExprUnaryLen = ExprUnaryLen,
	ExprBinaryAdd = ExprBinaryAdd,
	ExprBinarySub = ExprBinarySub,
	ExprBinaryMul = ExprBinaryMul,
	ExprBinaryDiv = ExprBinaryDiv,
	ExprBinaryFloorDiv = ExprBinaryFloorDiv,
	ExprBinaryMod = ExprBinaryMod,
	ExprBinaryPow = ExprBinaryPow,
	ExprBinaryConcat = ExprBinaryConcat,
	ExprBinaryCompareNe = ExprBinaryCompareNe,
	ExprBinaryCompareEq = ExprBinaryCompareEq,
	ExprBinaryCompareLt = ExprBinaryCompareLt,
	ExprBinaryCompareLe = ExprBinaryCompareLe,
	ExprBinaryCompareGt = ExprBinaryCompareGt,
	ExprBinaryCompareGe = ExprBinaryCompareGe,
	ExprBinaryAnd = ExprBinaryAnd,
	ExprBinaryOr = ExprBinaryOr,
	StatBlock = StatBlock,
	StatIf = StatIf,
	StatWhile = StatWhile,
	StatRepeat = StatRepeat,
	StatBreak = StatBreak,
	StatContinue = StatContinue,
	StatReturn = StatReturn,
	StatExpr = StatExpr,
	StatLocal = StatLocal,
	StatFor = StatFor,
	StatForIn = StatForIn,
	StatAssign = StatAssign,
	StatFunction = StatFunction,
	StatLocalFunction = StatLocalFunction,
	StatTypeAlias = StatTypeAlias,
	StatTypeFunction = StatTypeFunction,
	StatCompoundAdd = StatCompoundAdd,
	StatCompoundSub = StatCompoundSub,
	StatCompoundMul = StatCompoundMul,
	StatCompoundDiv = StatCompoundDiv,
	StatCompoundFloorDiv = StatCompoundFloorDiv,
	StatCompoundMod = StatCompoundMod,
	StatCompoundPow = StatCompoundPow,
	StatCompoundConcat = StatCompoundConcat,
	StatClass = StatClass,
	TypeReference = TypeReference,
	TypeTable = TypeTable,
	TypeUnion = TypeUnion,
	TypeGroup = TypeGroup,
	TypeFunction = TypeFunction,
	TypeIntersection = TypeIntersection,
	TypeOptional = TypeOptional,
	TypeSingletonBool = TypeSingletonBool,
	TypeSingletonString = TypeSingletonString,
	TypeTypeof = TypeTypeof,
	TypeIndexer = TypeIndexer,
	TypePackExplicit = TypePackExplicit,
	TypePackVariadic = TypePackVariadic,
	TypePackGeneric = TypePackGeneric,
	ExprError = ExprError,
	StatError = StatError,
	StatDeclare = StatDeclare,
})

const UNARY_MAP: { [string]: number } = table.freeze({
	Not = ExprUnaryNot,
	Minus = ExprUnaryMinus,
	Len = ExprUnaryLen,
}) :: any

const BINARY_MAP: { [string]: number } = table.freeze({
	Add = ExprBinaryAdd,
	Sub = ExprBinarySub,
	Mul = ExprBinaryMul,
	Div = ExprBinaryDiv,
	FloorDiv = ExprBinaryFloorDiv,
	Mod = ExprBinaryMod,
	Pow = ExprBinaryPow,
	Concat = ExprBinaryConcat,
	CompareNe = ExprBinaryCompareNe,
	CompareEq = ExprBinaryCompareEq,
	CompareLt = ExprBinaryCompareLt,
	CompareLe = ExprBinaryCompareLe,
	CompareGt = ExprBinaryCompareGt,
	CompareGe = ExprBinaryCompareGe,
	And = ExprBinaryAnd,
	Or = ExprBinaryOr,
}) :: any

const COMPOUND_MAP: { [string]: number } = table.freeze({
	Add = StatCompoundAdd,
	Sub = StatCompoundSub,
	Mul = StatCompoundMul,
	Div = StatCompoundDiv,
	FloorDiv = StatCompoundFloorDiv,
	Mod = StatCompoundMod,
	Pow = StatCompoundPow,
	Concat = StatCompoundConcat,
}) :: any

const DECL_MOD_MAP: { [string]: number } = table.freeze({
	None = 0,
	Local = 1,
	Const = 2,
	Export = 3,
}) :: any

const ITEM_KIND_MAP: { [string]: number } = table.freeze({
	List = 0,
	Record = 1,
	General = 2,
}) :: any

local function newTree(): CompileTree
	local lists: { number } = table.create(64) :: any
	lists[1] = 0
	return {
		nodes = table.create(128) :: any,
		locations = table.create(128) :: any,
		lists = lists,
		strings = table.create(64) :: any,
		stringByName = {},
		numbers = table.create(32) :: any,
		localName = table.create(32) :: any,
		localDepth = table.create(32) :: any,
		localLoopDepth = table.create(32) :: any,
		localShadow = table.create(32) :: any,
		localAnn = table.create(32) :: any,
		localFlags = table.create(32) :: any,
		localLoc = table.create(32) :: any,
		functions = table.create(16) :: any,
		aliases = table.create(8) :: any,
		classes = table.create(4) :: any,
		lineStarts = { 0 },
		hotcomments = {},
		source = "",
		nodeCount = 0,
		listTop = 1,
		stringCount = 0,
		numberCount = 0,
		localCount = 0,
		funcCount = 0,
		aliasCount = 0,
		classCount = 0,
		root = 0,
		hasRuntimeAnnotations = false,
		hasClasses = false,
		hasTypeExports = false,
	}
end

local function resetTree(t: CompileTree, source: string)
	local sc = t.stringCount
	if sc > 0 then
		local sbn = t.stringByName
		if sc <= 256 then
			local strs = t.strings
			for i = 1, sc do
				sbn[strs[i]] = nil
			end
		else
			table.clear(sbn)
		end
	elseif next(t.stringByName) ~= nil then
		table.clear(t.stringByName)
	end
	if t.funcCount > 0 then
		table.clear(t.functions)
	end
	if t.aliasCount > 0 then
		table.clear(t.aliases)
	end
	if t.classCount > 0 then
		table.clear(t.classes)
	end
	if #t.hotcomments > 0 then
		table.clear(t.hotcomments)
	end
	if #t.lineStarts > 1 then
		table.clear(t.lineStarts)
		t.lineStarts[1] = 0
	else
		t.lineStarts[1] = 0
	end
	t.lists[1] = 0
	t.source = source
	t.nodeCount = 0
	t.listTop = 1
	t.stringCount = 0
	t.numberCount = 0
	t.localCount = 0
	t.funcCount = 0
	t.aliasCount = 0
	t.classCount = 0
	t.root = 0
	t.hasRuntimeAnnotations = false
	t.hasClasses = false
	t.hasTypeExports = false
end

local function findLine0(lineStarts: { number }, n: number, offset: number?): number
	if n <= 1 or offset == nil or offset <= 0 then
		return 0
	end
	local lo, hi = 1, n
	while lo < hi do
		local mid = bit32.rshift(lo + hi + 1, 1)
		if lineStarts[mid] <= offset then
			lo = mid
		else
			hi = mid - 1
		end
	end
	return lo - 1
end

local AK = Arena.Kinds

-- Lower a lossless ParseResult into a flat vector-packed CompileTree so Ouro.compile(parseResult)
-- shares the exact same fast backend as Ouro.compile(source).
local function fromParseResult(pr: any, dst: CompileTree?): CompileTree
	local tree = dst or newTree()
	local src: string = pr.source
	resetTree(tree, src)

	local arena = pr.arena
	local aNodes = arena.nodes
	local aKinds = arena.kinds
	local aStarts = arena.starts
	local aFinishes = arena.finishes
	local aLf = arena.listFirsts
	local aLc = arena.listCounts
	local aLv = arena.listValues
	local aSyms = arena.symbols
	local aBinds = arena.bindings

	local prLs: { number } = pr.lineStarts
	local lsCount = #prLs
	local lineStarts = tree.lineStarts
	for i = 1, lsCount do
		lineStarts[i] = prLs[i]
	end
	if not pr.lineStartsComplete then
		local cur = lineStarts[lsCount] or 0
		while true do
			local nl = string.find(src, "\n", cur + 1, true)
			if not nl then
				break
			end
			lsCount += 1
			lineStarts[lsCount] = nl
			cur = nl
		end
	end

	-- Copy hotcomments
	if pr.hotcomments ~= nil and #pr.hotcomments > 0 then
		local hcs = tree.hotcomments
		for i = 1, #pr.hotcomments do
			local h = pr.hotcomments[i]
			hcs[i] = {
				header = h.header == true,
				content = h.content,
				start = h.start,
				finish = h.finish,
				line = findLine0(lineStarts, lsCount, h.start),
			}
		end
	end

	local nodes = tree.nodes
	local locs = tree.locations
	local lists = tree.lists
	local strings = tree.strings
	local strByName = tree.stringByName
	local numbers = tree.numbers
	local nodeCount = 0
	local listTop = 1
	local strCount = 0
	local numCount = 0

	-- Copy interned symbols 1:1 so symbol ids match
	for i = 1, #aSyms do
		local s = aSyms[i]
		strings[i] = s
		strByName[s] = i
	end
	strCount = #aSyms

	local function internStr(s: string): number
		local id = strByName[s]
		if id ~= nil then
			return id
		end
		strCount += 1
		strings[strCount] = s
		strByName[s] = strCount
		return strCount
	end

	local function addNode(k: number, a: number, b: number, sOff: number, eOff: number): number
		nodeCount += 1
		nodes[nodeCount] = vector.create(k, a, b)
		locs[nodeCount] = vector.create(sOff, eOff, findLine0(lineStarts, lsCount, sOff))
		return nodeCount
	end

	local function addNode2(
		k: number,
		a: number,
		b: number,
		c: number,
		d: number,
		e: number,
		sOff: number,
		eOff: number
	): number
		nodeCount += 1
		local id = nodeCount
		nodes[id] = vector.create(k, a, b)
		locs[id] = vector.create(sOff, eOff, findLine0(lineStarts, lsCount, sOff))
		nodeCount += 1
		nodes[nodeCount] = vector.create(c, d, e)
		locs[nodeCount] = locs[id]
		return id
	end

	local function allocList(n: number): number
		if n == 0 then
			return 1
		end
		listTop += 1
		local id = listTop
		lists[id] = n
		listTop += n
		return id
	end

	local lowerType: (number) -> number
	local lowerNode: (number) -> number

	-- Pre-copy all local bindings (1:1 ids)
	local bindCount = arena.bindingCount or #aBinds
	local lName = tree.localName
	local lDepth = tree.localDepth
	local lLoopDepth = tree.localLoopDepth
	local lShadow = tree.localShadow
	local lAnn = tree.localAnn
	local lFlags = tree.localFlags
	local lLoc = tree.localLoc
	for i = 1, bindCount do
		local b = aBinds[i]
		lName[i] = b.name
		lDepth[i] = b.functionDepth or 0
		lLoopDepth[i] = b.loopDepth or 0
		lShadow[i] = b.shadow or 0
		lAnn[i] = 0
		local fl = (if b.isConst then 1 else 0) + (if b.isExported then 2 else 0) + (if b.arg then 4 else 0)
		lFlags[i] = fl
		local bs = b.start or 0
		lLoc[i] = vector.create(bs, b.finish or bs, findLine0(lineStarts, lsCount, bs))
	end
	tree.localCount = bindCount

	local function lowerListNodes(lid: number, fn: (number) -> number): number
		if lid == 0 then
			return 1
		end
		local c = aLc[lid]
		if c == 0 then
			return 1
		end
		local f = aLf[lid]
		local tmp: { number } = table.create(c) :: any
		for i = 0, c - 1 do
			tmp[i + 1] = fn(aLv[f + i])
		end
		local out = allocList(c)
		for i = 1, c do
			lists[out + i] = tmp[i]
		end
		return out
	end

	local function copyIdList(lid: number): number
		if lid == 0 then
			return 1
		end
		local c = aLc[lid]
		if c == 0 then
			return 1
		end
		local f = aLf[lid]
		local out = allocList(c)
		for i = 0, c - 1 do
			lists[out + 1 + i] = aLv[f + i]
		end
		return out
	end

	local function copyGenericNames(lid: number): number
		if lid == 0 then
			return 1
		end
		local c = aLc[lid]
		if c == 0 then
			return 1
		end
		local f = aLf[lid]
		local out = allocList(c)
		for i = 0, c - 1 do
			lists[out + 1 + i] = aNodes[aLv[f + i]].name
		end
		return out
	end

	function lowerType(id: number): number
		if id == 0 then
			return 0
		end
		local k = aKinds[id]
		local n = aNodes[id]
		local sOff = aStarts[id] or 0
		local eOff = aFinishes[id] or sOff
		if k == AK.AstTypeReference then
			return addNode(TypeReference, n.name, n.prefix or 0, sOff, eOff)
		elseif k == AK.AstTypeTable then
			local propsList = 1
			if n.props ~= 0 and aLc[n.props] > 0 then
				local c = aLc[n.props]
				local f = aLf[n.props]
				local names: { number } = table.create(c) :: any
				local tys: { number } = table.create(c) :: any
				for i = 0, c - 1 do
					local pn = aNodes[aLv[f + i]]
					names[i + 1] = pn.name
					tys[i + 1] = lowerType(pn.type)
				end
				listTop += 1
				propsList = listTop
				lists[propsList] = c
				for i = 1, c do
					lists[propsList + (i - 1) * 2 + 1] = names[i]
					lists[propsList + (i - 1) * 2 + 2] = tys[i]
				end
				listTop += c * 2
			end
			local idxId = if n.indexer ~= 0 then lowerType(n.indexer) else 0
			return addNode(TypeTable, propsList, idxId, sOff, eOff)
		elseif k == AK.AstTableIndexer then
			return addNode(TypeIndexer, lowerType(n.indexType), lowerType(n.resultType), sOff, eOff)
		elseif k == AK.AstTypeUnion then
			return addNode(TypeUnion, lowerListNodes(n.types, lowerType), 0, sOff, eOff)
		elseif k == AK.AstTypeGroup then
			return addNode(TypeGroup, lowerType(n.type), 0, sOff, eOff)
		elseif k == AK.AstTypeOptional then
			return addNode(TypeOptional, 0, 0, sOff, eOff)
		elseif k == AK.AstTypeFunction then
			return addNode(TypeFunction, 0, 0, sOff, eOff)
		elseif k == AK.AstTypeIntersection then
			return addNode(TypeIntersection, 0, 0, sOff, eOff)
		elseif k == AK.AstTypeSingletonBool then
			return addNode(TypeSingletonBool, if n.value then 1 else 0, 0, sOff, eOff)
		elseif k == AK.AstTypeSingletonString then
			return addNode(TypeSingletonString, internStr(n.value), 0, sOff, eOff)
		elseif k == AK.AstTypeTypeof then
			return addNode(TypeTypeof, lowerNode(n.expr), 0, sOff, eOff)
		elseif k == AK.AstTypePackExplicit then
			return addNode(
				TypePackExplicit,
				lowerListNodes(n.types, lowerType),
				if n.tailType ~= 0 then lowerType(n.tailType) else 0,
				sOff,
				eOff
			)
		elseif k == AK.AstTypePackVariadic then
			return addNode(TypePackVariadic, 0, 0, sOff, eOff)
		elseif k == AK.AstTypePackGeneric then
			return addNode(TypePackGeneric, 0, 0, sOff, eOff)
		end
		return addNode(TypeReference, 0, 0, sOff, eOff)
	end

	-- Binding annotations lowered after `lowerNode` is defined (for `typeof(expr)`).
	local hasAnn = arena.hasRuntimeAnnotations == true

	function lowerNode(id: number): number
		if id == 0 then
			return 0
		end
		local k = aKinds[id]
		local n = aNodes[id]
		local sOff = aStarts[id] or 0
		local eOff = aFinishes[id] or sOff

		if k == AK.AstExprLocal then
			return addNode(ExprLocal, n["local"], if n.upvalue then 1 else 0, sOff, eOff)
		elseif k == AK.AstExprConstantNumber then
			numCount += 1
			numbers[numCount] = n.value
			return addNode(ExprConstantNumber, numCount, 0, sOff, eOff)
		elseif k == AK.AstExprConstantString then
			return addNode(ExprConstantString, internStr(n.value), 0, sOff, eOff)
		elseif k == AK.AstExprGlobal then
			return addNode(ExprGlobal, n.name, 0, sOff, eOff)
		elseif k == AK.AstExprBinary then
			return addNode(BINARY_MAP[n.op], lowerNode(n.left), lowerNode(n.right), sOff, eOff)
		elseif k == AK.AstExprCall then
			local ck = if n.self then ExprMethodCall elseif n.tableCall then ExprTableCall else ExprCall
			return addNode(ck, lowerNode(n.func), lowerListNodes(n.args, lowerNode), sOff, eOff)
		elseif k == AK.AstExprIndexName then
			local fl = if n.privateAccess then 1 else 0
			return addNode2(
				ExprIndexName,
				lowerNode(n.expr),
				n.index,
				n.indexStart or sOff,
				n.indexFinish or eOff,
				fl,
				sOff,
				eOff
			)
		elseif k == AK.AstExprIndexExpr then
			return addNode(ExprIndexExpr, lowerNode(n.expr), lowerNode(n.index), sOff, eOff)
		elseif k == AK.AstExprConstantNil then
			return addNode(ExprConstantNil, 0, 0, sOff, eOff)
		elseif k == AK.AstExprConstantBool then
			return addNode(ExprConstantBool, if n.value then 1 else 0, 0, sOff, eOff)
		elseif k == AK.AstExprGroup then
			return addNode(ExprGroup, lowerNode(n.expr), 0, sOff, eOff)
		elseif k == AK.AstExprUnary then
			return addNode(UNARY_MAP[n.op], lowerNode(n.expr), 0, sOff, eOff)
		elseif k == AK.AstExprVarargs then
			return addNode(ExprVarargs, 0, 0, sOff, eOff)
		elseif k == AK.AstExprTable then
			local itemsList = 1
			if n.items ~= 0 and aLc[n.items] > 0 then
				local c = aLc[n.items]
				local f = aLf[n.items]
				local ks: { number } = table.create(c) :: any
				local keys: { number } = table.create(c) :: any
				local vals: { number } = table.create(c) :: any
				for i = 0, c - 1 do
					local it = aLv[f + i]
					ks[i + 1] = ITEM_KIND_MAP[it.kind]
					keys[i + 1] = if it.key ~= 0 then lowerNode(it.key) else 0
					vals[i + 1] = lowerNode(it.value)
				end
				listTop += 1
				itemsList = listTop
				lists[itemsList] = c
				for i = 1, c do
					local base = itemsList + (i - 1) * 3
					lists[base + 1] = ks[i]
					lists[base + 2] = keys[i]
					lists[base + 3] = vals[i]
				end
				listTop += c * 3
			end
			return addNode(ExprTable, itemsList, 0, sOff, eOff)
		elseif k == AK.AstExprFunction then
			local isNative, isNoInline, isChecked = false, false, false
			if n.attributes ~= 0 and aLc[n.attributes] > 0 then
				local af, ac = aLf[n.attributes], aLc[n.attributes]
				for i = 0, ac - 1 do
					local attr = aNodes[aLv[af + i]]
					local atype = attr.type
					if atype == "Native" then
						isNative = true
					elseif atype == "Checked" then
						isChecked = true
					elseif attr.name ~= 0 and aSyms[attr.name] == "noinline" then
						isNoInline = true
					end
				end
			end
			local retAnn = if n.returnAnnotation ~= 0 then lowerType(n.returnAnnotation) else 0
			if retAnn ~= 0 then
				hasAnn = true
			end
			local bodyId = lowerNode(n.body)
			tree.funcCount += 1
			local fid = tree.funcCount
			tree.functions[fid] = {
				native = isNative,
				noInline = isNoInline,
				checked = isChecked,
				vararg = n.vararg == true,
				self = n.self or 0,
				args = copyIdList(n.args),
				generics = copyGenericNames(n.generics),
				returnAnnotation = retAnn,
				functionDepth = n.functionDepth or 0,
				debugname = n.debugname or 0,
				startLine = findLine0(lineStarts, lsCount, sOff),
				endLine = findLine0(lineStarts, lsCount, eOff),
			}
			return addNode(ExprFunction, bodyId, fid, sOff, eOff)
		elseif k == AK.AstExprTypeAssertion then
			local tyId = lowerType(n.annotation)
			if tyId ~= 0 then
				hasAnn = true
			end
			return addNode(ExprTypeAssertion, lowerNode(n.expr), tyId, sOff, eOff)
		elseif k == AK.AstExprIfElse then
			return addNode2(
				ExprIfElse,
				lowerNode(n.condition),
				lowerNode(n.trueExpr),
				lowerNode(n.falseExpr),
				n.conditionLocal or 0,
				0,
				sOff,
				eOff
			)
		elseif k == AK.AstExprInterpString then
			local strList = 1
			if n.strings ~= 0 and aLc[n.strings] > 0 then
				local c, f = aLc[n.strings], aLf[n.strings]
				strList = allocList(c)
				for i = 0, c - 1 do
					lists[strList + 1 + i] = internStr(aLv[f + i])
				end
			end
			return addNode(ExprInterpString, strList, lowerListNodes(n.expressions, lowerNode), sOff, eOff)
		elseif k == AK.AstExprInstantiate then
			return addNode(ExprInstantiate, lowerNode(n.expr), 0, sOff, eOff)
		elseif k == AK.AstStatBlock then
			return addNode(StatBlock, lowerListNodes(n.body, lowerNode), 0, sOff, eOff)
		elseif k == AK.AstStatLocal then
			return addNode(StatLocal, copyIdList(n.vars), lowerListNodes(n.values, lowerNode), sOff, eOff)
		elseif k == AK.AstStatAssign then
			return addNode(
				StatAssign,
				lowerListNodes(n.vars, lowerNode),
				lowerListNodes(n.values, lowerNode),
				sOff,
				eOff
			)
		elseif k == AK.AstStatCompoundAssign then
			return addNode(COMPOUND_MAP[n.op], lowerNode(n.var), lowerNode(n.value), sOff, eOff)
		elseif k == AK.AstStatExpr then
			return addNode(StatExpr, lowerNode(n.expr), 0, sOff, eOff)
		elseif k == AK.AstStatReturn then
			return addNode(StatReturn, lowerListNodes(n.list, lowerNode), 0, sOff, eOff)
		elseif k == AK.AstStatIf then
			return addNode2(
				StatIf,
				lowerNode(n.condition),
				lowerNode(n.thenbody),
				lowerNode(n.elsebody),
				n.conditionLocal or 0,
				0,
				sOff,
				eOff
			)
		elseif k == AK.AstStatWhile then
			return addNode2(
				StatWhile,
				lowerNode(n.condition),
				lowerNode(n.body),
				n.conditionLocal or 0,
				0,
				0,
				sOff,
				eOff
			)
		elseif k == AK.AstStatRepeat then
			return addNode(StatRepeat, lowerNode(n.condition), lowerNode(n.body), sOff, eOff)
		elseif k == AK.AstStatFor then
			return addNode2(
				StatFor,
				n.var,
				lowerNode(n.from),
				lowerNode(n.to),
				lowerNode(n.step),
				lowerNode(n.body),
				sOff,
				eOff
			)
		elseif k == AK.AstStatForIn then
			return addNode2(
				StatForIn,
				copyIdList(n.vars),
				lowerListNodes(n.values, lowerNode),
				lowerNode(n.body),
				0,
				0,
				sOff,
				eOff
			)
		elseif k == AK.AstStatLocalFunction then
			return addNode(StatLocalFunction, n.name, lowerNode(n.func), sOff, eOff)
		elseif k == AK.AstStatFunction then
			return addNode(StatFunction, lowerNode(n.name), lowerNode(n.func), sOff, eOff)
		elseif k == AK.AstStatBreak then
			return addNode(StatBreak, 0, 0, sOff, eOff)
		elseif k == AK.AstStatContinue then
			return addNode(StatContinue, 0, 0, sOff, eOff)
		elseif k == AK.AstStatTypeAlias then
			tree.aliasCount += 1
			local aid = tree.aliasCount
			local tyId = lowerType(n.type)
			if n.exported then
				tree.hasTypeExports = true
			end
			tree.aliases[aid] = {
				name = n.name,
				generics = copyGenericNames(n.generics),
				type = tyId,
				exported = n.exported == true,
			}
			return addNode(StatTypeAlias, aid, 0, sOff, eOff)
		elseif k == AK.AstStatTypeFunction then
			if n.exported then
				tree.hasTypeExports = true
			end
			return addNode(StatTypeFunction, lowerNode(n.body), if n.exported then 1 else 0, sOff, eOff)
		elseif k == AK.AstStatClass then
			tree.hasClasses = true
			local mems: { ClassMemberRecord } = {}
			if n.members ~= 0 and aLc[n.members] > 0 then
				local mf, mc = aLf[n.members], aLc[n.members]
				for i = 0, mc - 1 do
					local mid = aLv[mf + i]
					local mk, m = aKinds[mid], aNodes[mid]
					local ms, me = aStarts[mid], aFinishes[mid]
					if mk == AK.AstClassProperty then
						mems[#mems + 1] = {
							isMethod = false,
							isPrivate = m.access == "Private",
							name = m.name,
							func = 0,
							startOff = ms,
							endOff = me,
							nameStart = m.nameStart or ms,
							nameEnd = m.nameFinish or me,
							line = findLine0(lineStarts, lsCount, ms),
						}
					elseif mk == AK.AstClassMethod then
						mems[#mems + 1] = {
							isMethod = true,
							isPrivate = m.access == "Private",
							name = m.functionName,
							func = lowerNode(m["function"]),
							startOff = ms,
							endOff = me,
							nameStart = ms,
							nameEnd = me,
							line = findLine0(lineStarts, lsCount, ms),
						}
					end
				end
			end
			tree.classCount += 1
			local cid = tree.classCount
			local dm = DECL_MOD_MAP[n.declModifier] or 0
			tree.classes[cid] = {
				declModifier = dm,
				localName = n.localName or 0,
				exprName = if dm == 0 and n.exprName ~= 0 then lowerNode(n.exprName) else 0,
				super = if n.super ~= 0 then lowerNode(n.super) else 0,
				open = n.open == true,
				members = mems,
			}
			return addNode(StatClass, cid, 0, sOff, eOff)
		elseif k == AK.AstExprError then
			return addNode(ExprError, 0, 0, sOff, eOff)
		elseif k == AK.AstStatError then
			return addNode(StatError, 0, 0, sOff, eOff)
		end
		return addNode(StatDeclare, 0, 0, sOff, eOff)
	end

	for i = 1, bindCount do
		local ann = aBinds[i].annotation
		if ann ~= nil and ann ~= 0 then
			lAnn[i] = lowerType(ann)
			hasAnn = true
		end
	end

	tree.root = lowerNode(pr.root)
	tree.nodeCount = nodeCount
	tree.listTop = listTop
	tree.stringCount = strCount
	tree.numberCount = numCount
	tree.hasRuntimeAnnotations = hasAnn
	tree.hasClasses = tree.hasClasses or (arena.hasClasses == true)
	return tree
end

return table.freeze({
	Kinds = Kinds,
	newTree = newTree,
	resetTree = resetTree,
	fromParseResult = fromParseResult,
})
