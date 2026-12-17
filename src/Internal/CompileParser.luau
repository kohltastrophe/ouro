--!strict
--!optimize 2
--!native
-- Fast scalar-state Luau 0.750 recursive-descent parser emitting flat vector-packed CompileSyntax.
-- Returns `CompileTree?`; returns `nil` on syntax errors or experimental/custom-checkpoint constructs
-- so the caller falls back to the lossless Parser + CompileSyntax.fromParseResult adapter.

local CompileLexer = require("./CompileLexer")
local CompileSyntax = require("./CompileSyntax")

type CompileTree = CompileSyntax.CompileTree

-- Token constants (mirror src/Tokens.luau for constant folding)
const Eof = 0
const Hash = 35
const Ampersand = 38
const OpenParen = 40
const CloseParen = 41
const Comma = 44
const Minus = 45
const Dot = 46
const Colon = 58
const Semicolon = 59
const Less = 60
const Equals = 61
const Greater = 62
const Question = 63
const OpenBracket = 91
const CloseBracket = 93
const OpenBrace = 123
const Pipe = 124
const CloseBrace = 125
const Equal = 257
const LessEqual = 258
const GreaterEqual = 259
const NotEqual = 260
const Dot2 = 261
const Dot3 = 262
const SkinnyArrow = 263
const DoubleColon = 264
const FloorDiv = 265
const InterpStringBegin = 266
const InterpStringMid = 267
const InterpStringEnd = 268
const InterpStringSimple = 269
const AddAssign = 270
const ConcatAssign = 277
const RawString = 278
const QuotedString = 279
const Number = 280
const Name = 281
const Attribute = 284
const AttributeOpen = 285
const ReservedAnd = 291
const ReservedBreak = 292
const ReservedDo = 293
const ReservedElse = 294
const ReservedElseif = 295
const ReservedEnd = 296
const ReservedFalse = 297
const ReservedFor = 298
const ReservedFunction = 299
const ReservedIf = 300
const ReservedIn = 301
const ReservedLocal = 302
const ReservedNil = 303
const ReservedNot = 304
const ReservedOr = 305
const ReservedRepeat = 306
const ReservedReturn = 307
const ReservedThen = 308
const ReservedTrue = 309
const ReservedUntil = 310
const ReservedWhile = 311

-- CompileSyntax node kind constants (mirror CompileSyntax.luau)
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

-- Operator precedence & kind lookup tables (indexed by token kind < 320)
const BIN_LEFT = buffer.create(320)
const BIN_RIGHT = buffer.create(320)
const BIN_KIND = buffer.create(320)
const SUFFIX_START = buffer.create(320)

for _, tok in { 46, 58, 91, 40, 123, QuotedString, RawString, Less } do
	buffer.writeu8(SUFFIX_START, tok, 1)
end

-- Binary operators: Add=0, Sub=1, Mul=2, Div=3, FloorDiv=4, Mod=5, Pow=6, Concat=7,
-- CompareNe=8, CompareEq=9, CompareLt=10, CompareLe=11, CompareGt=12, CompareGe=13, And=14, Or=15
const BIN_DEFS: { { number } } = {
	{ 43, 6, 6, 0 }, -- +
	{ 45, 6, 6, 1 }, -- -
	{ 42, 7, 7, 2 }, -- *
	{ 47, 7, 7, 3 }, -- /
	{ FloorDiv, 7, 7, 4 }, -- //
	{ 37, 7, 7, 5 }, -- %
	{ 94, 10, 9, 6 }, -- ^
	{ Dot2, 5, 4, 7 }, -- ..
	{ NotEqual, 3, 3, 8 }, -- ~=
	{ Equal, 3, 3, 9 }, -- ==
	{ Less, 3, 3, 10 }, -- <
	{ LessEqual, 3, 3, 11 }, -- <=
	{ Greater, 3, 3, 12 }, -- >
	{ GreaterEqual, 3, 3, 13 }, -- >=
	{ ReservedAnd, 2, 2, 14 }, -- and
	{ ReservedOr, 1, 1, 15 }, -- or
}
for _, d in BIN_DEFS do
	buffer.writeu8(BIN_LEFT, d[1], d[2])
	buffer.writeu8(BIN_RIGHT, d[1], d[3])
	buffer.writeu8(BIN_KIND, d[1], ExprBinaryAdd + d[4])
end

-- Compound op order matches Tokens.AddAssign..ConcatAssign (270..277):
-- Add=270, Sub=271, Mul=272, Div=273, FloorDiv=274, Mod=275, Pow=276, Concat=277

const FALLBACK_SIGNAL = table.freeze({ fallback = true })
local function bail(): never
	error(FALLBACK_SIGNAL, 0)
end

-- Active scalar parser state
local nextTok = CompileLexer.nextToken
local internStr = CompileLexer.internString
local getNumVal = CompileLexer.getNumVal
local getStrVal = CompileLexer.getStrVal

local tree: CompileTree = CompileSyntax.newTree()
local nodes: { vector } = tree.nodes
local locs: { vector } = tree.locations
local lists: { number } = tree.lists
local strings: { string } = tree.strings
local numbers: { number } = tree.numbers
local lName: { number } = tree.localName
local lDepth: { number } = tree.localDepth
local lLoopDepth: { number } = tree.localLoopDepth
local lShadow: { number } = tree.localShadow
local lAnn: { number } = tree.localAnn
local lFlags: { number } = tree.localFlags
local lLoc: { vector } = tree.localLoc

local nodeCount = 0
local listTop = 1
local numCount = 0
local localCount = 0
local funcCount = 0
local aliasCount = 0

-- Current token scalar state
local tKind = 0
local tStart = 0
local tEnd = 0
local tLine = 0
local tEndLine = 0
local tSym = 0
local tNum = 0
local tNumValid = true
local tStr = ""
local prevEnd = 0
local prevLine = 0

-- One-slot scalar lookahead
local hasAhead = false
local aKind = 0
local aStart = 0
local aEnd = 0
local aLine = 0
local aEndLine = 0
local aSym = 0
local aNum = 0
local aNumValid = true
local aStr = ""

-- Scope and scratch stacks
local nameToLocal: { [number]: number } = {}
local scopeStack: { number } = table.create(64) :: any
local scopeTop = 0
local scratch: { number } = table.create(128) :: any
local scratchTop = 0
local funcDepth = 0
local loopDepth = 0
local blockDepth = 0
local recDepth = 0
local recLimit = 1000
local allowConst = false
local allowExplicitTypeInst = true
local allowGenericAttrs = true
local allowTypeFuncs = true
local hasRuntimeAnn = false
local hasTypeExports = false

-- Contextual keywords checked directly against interned `strings[sym]` (zero upfront interning per parse)

local function advance()
	prevEnd = tEnd
	prevLine = tEndLine
	if hasAhead then
		hasAhead = false
		tKind, tStart, tEnd, tLine, tEndLine, tSym = aKind, aStart, aEnd, aLine, aEndLine, aSym
		tNum, tNumValid, tStr = aNum, aNumValid, aStr
		return
	end
	local k, s, e, l, el, sym = nextTok()
	tKind, tStart, tEnd, tLine, tEndLine, tSym = k, s, e, l, el, sym
	if k == Number then
		tNum, tNumValid = getNumVal()
		if not tNumValid then
			bail()
		end
	elseif k == QuotedString or k == RawString or (k >= InterpStringBegin and k <= InterpStringSimple) then
		tStr = getStrVal()
	elseif k >= 286 and k <= 290 then
		bail()
	end
end

local function peekKind(): number
	if not hasAhead then
		local k, s, e, l, el, sym = nextTok()
		hasAhead = true
		aKind, aStart, aEnd, aLine, aEndLine, aSym = k, s, e, l, el, sym
		if k == Number then
			aNum, aNumValid = getNumVal()
			if not aNumValid then
				bail()
			end
		elseif k == QuotedString or k == RawString or (k >= InterpStringBegin and k <= InterpStringSimple) then
			aStr = getStrVal()
		elseif k >= 286 and k <= 290 then
			bail()
		end
	end
	return aKind
end

local function expect(k: number)
	if tKind ~= k then
		bail()
	end
	advance()
end

local function addNode(k: number, a: number, b: number, sOff: number, eOff: number, line0: number): number
	nodeCount += 1
	nodes[nodeCount] = vector.create(k, a, b)
	locs[nodeCount] = vector.create(sOff, eOff, line0)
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
	eOff: number,
	line0: number
): number
	nodeCount += 1
	local id = nodeCount
	nodes[id] = vector.create(k, a, b)
	locs[id] = vector.create(sOff, eOff, line0)
	nodeCount += 1
	nodes[nodeCount] = vector.create(c, d, e)
	locs[nodeCount] = locs[id]
	return id
end

local function commitList(base: number): number
	local count = scratchTop - base
	scratchTop = base
	if count <= 0 then
		return 1
	end
	listTop += 1
	local id = listTop
	lists[id] = count
	for i = 1, count do
		lists[id + i] = scratch[base + i]
	end
	listTop += count
	return id
end

local function commitTriples(base: number): number
	local words = scratchTop - base
	scratchTop = base
	if words <= 0 then
		return 1
	end
	listTop += 1
	local id = listTop
	lists[id] = words // 3
	for i = 1, words do
		lists[id + i] = scratch[base + i]
	end
	listTop += words
	return id
end

local function commitPairs(base: number): number
	local words = scratchTop - base
	scratchTop = base
	if words <= 0 then
		return 1
	end
	listTop += 1
	local id = listTop
	lists[id] = words // 2
	for i = 1, words do
		lists[id + i] = scratch[base + i]
	end
	listTop += words
	return id
end

local function bindLocal(sym: number, sOff: number, eOff: number, line0: number, ann: number, flags: number): number
	localCount += 1
	local lid = localCount
	lName[lid] = sym
	lDepth[lid] = funcDepth
	lLoopDepth[lid] = loopDepth
	lShadow[lid] = nameToLocal[sym] or 0
	lAnn[lid] = ann
	lFlags[lid] = flags
	lLoc[lid] = vector.create(sOff, eOff, line0)
	if ann ~= 0 then
		hasRuntimeAnn = true
	end
	return lid
end

local function activateLocal(lid: number)
	local sym = lName[lid]
	lShadow[lid] = nameToLocal[sym] or 0
	nameToLocal[sym] = lid
	scopeTop += 1
	scopeStack[scopeTop] = lid
end

local function popScope(mark: number)
	while scopeTop > mark do
		local lid = scopeStack[scopeTop]
		scopeTop -= 1
		local prev = lShadow[lid]
		if prev ~= 0 then
			nameToLocal[lName[lid]] = prev
		else
			nameToLocal[lName[lid]] = nil
		end
	end
end

local function enterRec()
	recDepth += 1
	if recDepth > recLimit then
		bail()
	end
end

local parseExpr: (number?) -> number
local parseBlock: (boolean?) -> number
local parseType: (boolean?) -> number
local parseTypePack: () -> number
local parseFunctionBody: (boolean, number, number, number, boolean, boolean, boolean) -> number

-- ---- Type Parsing ----

local function parseTypeParams(): number
	local base = scratchTop
	if tKind == Less then
		advance()
		if tKind == Greater then
			bail()
		end
		while true do
			if tKind == Name and peekKind() == Dot3 then
				advance()
				advance()
			elseif tKind == OpenParen then
				parseTypePack()
			else
				parseType(false)
			end
			if tKind == Comma then
				advance()
				if tKind == Greater then
					bail()
				end
			else
				break
			end
		end
		expect(Greater)
	end
	scratchTop = base
	return 1
end

local function parseGenericList(withDefault: boolean): number
	if tKind ~= Less then
		return 1
	end
	advance()
	if tKind == Greater then
		bail()
	end
	local base = scratchTop
	local seenPack = false
	while true do
		if tKind ~= Name then
			bail()
		end
		local sym = tSym
		advance()
		if tKind == Dot3 then
			seenPack = true
			advance()
			if withDefault and tKind == Equals then
				advance()
				if tKind ~= OpenParen and tKind ~= Dot3 and not (tKind == Name and peekKind() == Dot3) then
					bail()
				end
				parseTypePack()
			end
		else
			if seenPack then
				bail()
			end
			scratchTop += 1
			scratch[scratchTop] = sym
			if withDefault and tKind == Equals then
				advance()
				parseType(false)
			end
		end
		if tKind == Comma then
			advance()
			if tKind == Greater then
				bail()
			end
		else
			break
		end
	end
	expect(Greater)
	return commitList(base)
end

local function parseTableType(): number
	local sOff, sLine = tStart, tLine
	expect(OpenBrace)
	local base = scratchTop
	local indexer = 0
	local isArrayLike = false
	while tKind ~= CloseBrace do
		-- Optional read/write access modifier
		if tKind == Name and (strings[tSym] == "read" or strings[tSym] == "write") then
			local pk = peekKind()
			if pk == OpenBracket or pk == Name then
				advance()
			end
		end
		if tKind == OpenBracket then
			local isOff, isLine = tStart, tLine
			advance()
			if (tKind == QuotedString or tKind == RawString) and peekKind() == CloseBracket then
				if string.find(tStr, "\0", 1, true) ~= nil then
					bail()
				end
				local propName = internStr(tStr)
				advance()
				expect(CloseBracket)
				expect(Colon)
				local pty = parseType(false)
				scratchTop += 1
				scratch[scratchTop] = propName
				scratchTop += 1
				scratch[scratchTop] = pty
			else
				if indexer ~= 0 then
					bail()
				end
				local idxT = parseType(false)
				expect(CloseBracket)
				expect(Colon)
				local resT = parseType(false)
				indexer = addNode(TypeIndexer, idxT, resT, isOff, prevEnd, isLine)
			end
		elseif tKind == Name and peekKind() == Colon then
			local propName = tSym
			advance()
			advance()
			local pty = parseType(false)
			scratchTop += 1
			scratch[scratchTop] = propName
			scratchTop += 1
			scratch[scratchTop] = pty
		else
			if indexer ~= 0 or scratchTop > base or isArrayLike then
				bail()
			end
			local elS, elL = tStart, tLine
			local resT = parseType(false)
			local numSym = internStr("number")
			local idxT = addNode(TypeReference, numSym, 0, elS, prevEnd, elL)
			indexer = addNode(TypeIndexer, idxT, resT, elS, prevEnd, elL)
			isArrayLike = true
			if tKind == Comma or tKind == Semicolon then
				advance()
			end
			break
		end
		if tKind == Comma or tKind == Semicolon then
			advance()
		else
			break
		end
	end
	expect(CloseBrace)
	local propsList = commitPairs(base)
	return addNode(TypeTable, propsList, indexer, sOff, prevEnd, sLine)
end

local function parseFnTypeParams()
	while tKind ~= CloseParen do
		if tKind == Dot3 then
			advance()
			parseType(false)
			break
		elseif tKind == Name and peekKind() == Colon then
			advance()
			advance()
			parseType(false)
		elseif tKind == Name and peekKind() == Dot3 then
			advance()
			advance()
			break
		else
			parseType(false)
		end
		if tKind == Comma then
			advance()
		else
			break
		end
	end
	expect(CloseParen)
	expect(SkinnyArrow)
	parseTypePack()
end

local function parseFunctionType(allowEmptyGenerics: boolean): number
	local sOff, sLine = tStart, tLine
	if tKind == Less then
		parseGenericList(allowEmptyGenerics)
	end
	expect(OpenParen)
	parseFnTypeParams()
	return addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
end

local function parseSimpleType(allowPack: boolean): number
	enterRec()
	local sOff, sLine = tStart, tLine
	local res: number
	if tKind == ReservedNil then
		advance()
		res = addNode(TypeReference, internStr("nil"), 0, sOff, prevEnd, sLine)
	elseif tKind == ReservedTrue or tKind == ReservedFalse then
		local v = if tKind == ReservedTrue then 1 else 0
		advance()
		res = addNode(TypeSingletonBool, v, 0, sOff, prevEnd, sLine)
	elseif tKind == QuotedString or tKind == RawString then
		local sid = internStr(tStr)
		advance()
		res = addNode(TypeSingletonString, sid, 0, sOff, prevEnd, sLine)
	elseif tKind == OpenBrace then
		res = parseTableType()
	elseif tKind == Less then
		res = parseFunctionType(false)
	elseif tKind == OpenParen then
		-- Could be grouped type `(T)` or function type `(a: T) -> R` or `() -> R`
		advance()
		if tKind == CloseParen then
			advance()
			expect(SkinnyArrow)
			parseTypePack()
			res = addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
		elseif tKind == Dot3 or (tKind == Name and (peekKind() == Colon or peekKind() == Dot3)) then
			-- Definitely a function type
			parseFnTypeParams()
			res = addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
		else
			local first = parseType(false)
			if tKind == Comma then
				-- Multi-arg function type `(T1, T2) -> R`
				while tKind == Comma do
					advance()
					if tKind == Dot3 then
						advance()
						parseType(false)
						break
					elseif tKind == Name and peekKind() == Colon then
						advance()
						advance()
						parseType(false)
					elseif tKind == Name and peekKind() == Dot3 then
						advance()
						advance()
						break
					else
						parseType(false)
					end
				end
				expect(CloseParen)
				expect(SkinnyArrow)
				parseTypePack()
				res = addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
			else
				expect(CloseParen)
				if tKind == SkinnyArrow then
					advance()
					parseTypePack()
					res = addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
				else
					res = addNode(TypeGroup, first, 0, sOff, prevEnd, sLine)
				end
			end
		end
	elseif tKind == Name then
		if strings[tSym] == "typeof" and peekKind() == OpenParen then
			advance()
			expect(OpenParen)
			local ex = parseExpr(0)
			expect(CloseParen)
			res = addNode(TypeTypeof, ex, 0, sOff, prevEnd, sLine)
		else
			local nameSym = tSym
			local prefixSym = 0
			advance()
			if tKind == Dot then
				advance()
				if tKind ~= Name then
					bail()
				end
				prefixSym = nameSym
				nameSym = tSym
				advance()
			end
			if tKind == Less then
				parseTypeParams()
			end
			res = addNode(TypeReference, nameSym, prefixSym, sOff, prevEnd, sLine)
		end
	else
		bail()
	end
	if tKind == Question then
		advance()
		res = addNode(TypeOptional, res, 0, sOff, prevEnd, sLine)
	end
	recDepth -= 1
	return res
end

function parseType(inUnionOrInter: boolean?): number
	enterRec()
	local sOff, sLine = tStart, tLine
	local leadPipe = tKind == Pipe
	local leadAmp = tKind == Ampersand
	if leadPipe or leadAmp then
		advance()
	end
	local first = parseSimpleType(false)
	if leadPipe or tKind == Pipe then
		local base = scratchTop
		scratchTop += 1
		scratch[scratchTop] = first
		while tKind == Pipe do
			advance()
			scratchTop += 1
			scratch[scratchTop] = parseSimpleType(false)
		end
		recDepth -= 1
		return addNode(TypeUnion, commitList(base), 0, sOff, prevEnd, sLine)
	elseif leadAmp or tKind == Ampersand then
		while tKind == Ampersand do
			advance()
			parseSimpleType(false)
		end
		recDepth -= 1
		return addNode(TypeIntersection, 0, 0, sOff, prevEnd, sLine)
	end
	recDepth -= 1
	return first
end

function parseTypePack(): number
	enterRec()
	local sOff, sLine = tStart, tLine
	if tKind == Dot3 then
		advance()
		parseType(false)
		recDepth -= 1
		return addNode(TypePackVariadic, 0, 0, sOff, prevEnd, sLine)
	elseif tKind == Name and peekKind() == Dot3 then
		advance()
		advance()
		recDepth -= 1
		return addNode(TypePackGeneric, 0, 0, sOff, prevEnd, sLine)
	elseif tKind == OpenParen then
		-- Return type pack `(T1, T2)` or function type `(T1) -> R`
		advance()
		if tKind == CloseParen then
			advance()
			if tKind == SkinnyArrow then
				advance()
				parseTypePack()
				local fnT = addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
				local base = scratchTop
				scratchTop += 1
				scratch[scratchTop] = fnT
				recDepth -= 1
				return addNode(TypePackExplicit, commitList(base), 0, sOff, prevEnd, sLine)
			end
			recDepth -= 1
			return addNode(TypePackExplicit, 1, 0, sOff, prevEnd, sLine)
		end
		-- Check if function param syntax `(name: T)` inside return pack
		if tKind == Name and peekKind() == Colon then
			parseFnTypeParams()
			local fnT = addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
			local base = scratchTop
			scratchTop += 1
			scratch[scratchTop] = fnT
			recDepth -= 1
			return addNode(TypePackExplicit, commitList(base), 0, sOff, prevEnd, sLine)
		end
		local base = scratchTop
		local tail = 0
		while tKind ~= CloseParen do
			if tKind == Dot3 then
				local ts, tl = tStart, tLine
				advance()
				parseType(false)
				tail = addNode(TypePackVariadic, 0, 0, ts, prevEnd, tl)
				break
			elseif tKind == Name and peekKind() == Dot3 then
				local ts, tl = tStart, tLine
				advance()
				advance()
				tail = addNode(TypePackGeneric, 0, 0, ts, prevEnd, tl)
				break
			else
				scratchTop += 1
				scratch[scratchTop] = parseType(false)
			end
			if tKind == Comma then
				advance()
			else
				break
			end
		end
		expect(CloseParen)
		if tKind == SkinnyArrow then
			scratchTop = base
			advance()
			parseTypePack()
			local fnT = addNode(TypeFunction, 0, 0, sOff, prevEnd, sLine)
			scratchTop += 1
			scratch[scratchTop] = fnT
			recDepth -= 1
			return addNode(TypePackExplicit, commitList(base), 0, sOff, prevEnd, sLine)
		end
		-- Check if `(T) | U` or `(T)?` or `(T) & U`
		if scratchTop - base == 1 and tail == 0 and (tKind == Pipe or tKind == Ampersand or tKind == Question) then
			local inner = scratch[base + 1]
			scratchTop = base
			local grp = addNode(TypeGroup, inner, 0, sOff, prevEnd, sLine)
			if tKind == Question then
				advance()
				grp = addNode(TypeOptional, grp, 0, sOff, prevEnd, sLine)
			end
			if tKind == Pipe then
				scratchTop += 1
				scratch[scratchTop] = grp
				while tKind == Pipe do
					advance()
					scratchTop += 1
					scratch[scratchTop] = parseSimpleType(false)
				end
				grp = addNode(TypeUnion, commitList(base), 0, sOff, prevEnd, sLine)
			elseif tKind == Ampersand then
				while tKind == Ampersand do
					advance()
					parseSimpleType(false)
				end
				grp = addNode(TypeIntersection, 0, 0, sOff, prevEnd, sLine)
			end
			scratchTop += 1
			scratch[scratchTop] = grp
			recDepth -= 1
			return addNode(TypePackExplicit, commitList(base), 0, sOff, prevEnd, sLine)
		end
		recDepth -= 1
		return addNode(TypePackExplicit, commitList(base), tail, sOff, prevEnd, sLine)
	else
		local t = parseType(false)
		local base = scratchTop
		scratchTop += 1
		scratch[scratchTop] = t
		recDepth -= 1
		return addNode(TypePackExplicit, commitList(base), 0, sOff, prevEnd, sLine)
	end
end

-- ---- Expression Parsing ----

local function parseTableCtor(): number
	local sOff, sLine = tStart, tLine
	expect(OpenBrace)
	local base = scratchTop
	while tKind ~= CloseBrace do
		local ik = 0
		local key = 0
		local val: number
		if tKind == OpenBracket then
			advance()
			key = parseExpr(0)
			expect(CloseBracket)
			expect(Equals)
			val = parseExpr(0)
			ik = 2 -- General
		elseif tKind == Name and peekKind() == Equals then
			local kSym, ks, ke, kl = tSym, tStart, tEnd, tLine
			advance()
			advance()
			key = addNode(ExprConstantString, kSym, 0, ks, ke, kl)
			val = parseExpr(0)
			if nodes[val].x == ExprFunction then
				tree.functions[nodes[val].z].debugname = kSym
			end
			ik = 1 -- Record
		else
			val = parseExpr(0)
			ik = 0 -- List
		end
		scratchTop += 1
		scratch[scratchTop] = ik
		scratchTop += 1
		scratch[scratchTop] = key
		scratchTop += 1
		scratch[scratchTop] = val
		if tKind == Comma or tKind == Semicolon then
			advance()
		else
			break
		end
	end
	expect(CloseBrace)
	return addNode(ExprTable, commitTriples(base), 0, sOff, prevEnd, sLine)
end

local function parseInterpString(): number
	local sOff, sLine = tStart, tLine
	local strBase = scratchTop
	local exprBuf: { number } = {}
	local nExpr = 0
	scratchTop += 1
	scratch[scratchTop] = internStr(tStr)
	advance()
	while true do
		nExpr += 1
		exprBuf[nExpr] = parseExpr(0)
		if tKind == InterpStringMid then
			scratchTop += 1
			scratch[scratchTop] = internStr(tStr)
			advance()
		elseif tKind == InterpStringEnd then
			scratchTop += 1
			scratch[scratchTop] = internStr(tStr)
			advance()
			break
		else
			bail()
		end
	end
	local strList = commitList(strBase)
	local eBase = scratchTop
	for i = 1, nExpr do
		scratchTop += 1
		scratch[scratchTop] = exprBuf[i]
	end
	local exprList = commitList(eBase)
	return addNode(ExprInterpString, strList, exprList, sOff, prevEnd, sLine)
end

local function parseIfExpr(): number
	local sOff, sLine = tStart, tLine
	advance() -- consume `if` or `elseif`
	if tKind == ReservedLocal then
		bail() -- let lossless parser handle experimental if-local
	end
	local cond = parseExpr(0)
	expect(ReservedThen)
	local trueEx = parseExpr(0)
	local falseEx: number
	if tKind == ReservedElseif then
		falseEx = parseIfExpr()
	else
		expect(ReservedElse)
		falseEx = parseExpr(0)
	end
	return addNode2(ExprIfElse, cond, trueEx, falseEx, 0, 0, sOff, prevEnd, sLine)
end

local function parseCallArgs(sOff: number, sLine: number, fnExpr: number, isMethod: boolean): number
	local base = scratchTop
	local isTableCall = false
	if tKind == OpenParen then
		if tLine ~= prevLine and prevEnd > 0 then
			-- Ambiguous syntax check: newline before '(' only error if statement-level; handled by caller
		end
		advance()
		if tKind ~= CloseParen then
			while true do
				scratchTop += 1
				scratch[scratchTop] = parseExpr(0)
				if tKind == Comma then
					advance()
				else
					break
				end
			end
		end
		expect(CloseParen)
	elseif tKind == OpenBrace then
		isTableCall = true
		scratchTop += 1
		scratch[scratchTop] = parseTableCtor()
	elseif tKind == QuotedString or tKind == RawString then
		local ss, se, sl, sid = tStart, tEnd, tLine, internStr(tStr)
		advance()
		scratchTop += 1
		scratch[scratchTop] = addNode(ExprConstantString, sid, 0, ss, se, sl)
	else
		bail()
	end
	local ck = if isMethod then ExprMethodCall elseif isTableCall then ExprTableCall else ExprCall
	return addNode(ck, fnExpr, commitList(base), sOff, prevEnd, sLine)
end

local function parsePrimarySuffix(sOff: number, sLine: number, expr: number, asStat: boolean): number
	while true do
		local k = tKind
		if k == Dot then
			advance()
			if tKind ~= Name then
				bail()
			end
			local idxSym, isOff, isEnd = tSym, tStart, tEnd
			advance()
			expr = addNode2(ExprIndexName, expr, idxSym, isOff, isEnd, 0, sOff, isEnd, sLine)
		elseif k == OpenBracket then
			advance()
			local idx = parseExpr(0)
			expect(CloseBracket)
			expr = addNode(ExprIndexExpr, expr, idx, sOff, prevEnd, sLine)
		elseif k == Colon then
			advance()
			if tKind ~= Name then
				bail()
			end
			local mSym, msOff, msEnd = tSym, tStart, tEnd
			advance()
			local idxNode = addNode2(ExprIndexName, expr, mSym, msOff, msEnd, 0, sOff, msEnd, sLine)
			expr = parseCallArgs(sOff, sLine, idxNode, true)
		elseif k == OpenParen then
			if asStat and tLine ~= prevLine then
				bail() -- Ambiguous syntax on newline before '('
			end
			expr = parseCallArgs(sOff, sLine, expr, false)
		elseif k == OpenBrace or k == QuotedString or k == RawString then
			expr = parseCallArgs(sOff, sLine, expr, false)
		elseif k == Less and allowExplicitTypeInst and peekKind() == Less then
			-- Explicit type instantiation `f<<T>>`
			advance()
			advance()
			if tKind == Greater then
				bail()
			end
			while true do
				if tKind == OpenParen then
					parseTypePack()
				elseif tKind == Dot3 then
					advance()
					parseType(false)
				elseif tKind == Name and peekKind() == Dot3 then
					advance()
					advance()
				else
					parseType(false)
				end
				if tKind == Comma then
					advance()
					if tKind == Greater then
						bail()
					end
				else
					break
				end
			end
			expect(Greater)
			expect(Greater)
			expr = addNode(ExprInstantiate, expr, 0, sOff, prevEnd, sLine)
		else
			break
		end
	end
	return expr
end

local function parseIdentExpr(sym: number, sOff: number, eOff: number, line0: number): number
	local lid = nameToLocal[sym]
	if lid ~= nil then
		local isUp = if lDepth[lid] < funcDepth then 1 else 0
		return addNode(ExprLocal, lid, isUp, sOff, eOff, line0)
	end
	return addNode(ExprGlobal, sym, 0, sOff, eOff, line0)
end

local function parseSimpleExpr(): number
	local k = tKind
	local sOff, eOff, sLine = tStart, tEnd, tLine
	if k == Number then
		local v = tNum
		advance()
		numCount += 1
		numbers[numCount] = v
		return addNode(ExprConstantNumber, numCount, 0, sOff, eOff, sLine)
	elseif k == QuotedString or k == RawString then
		local sid = internStr(tStr)
		advance()
		return addNode(ExprConstantString, sid, 0, sOff, eOff, sLine)
	elseif k == InterpStringSimple then
		local sid = internStr(tStr)
		advance()
		local base = scratchTop
		scratchTop += 1
		scratch[scratchTop] = sid
		return addNode(ExprInterpString, commitList(base), 1, sOff, eOff, sLine)
	elseif k == InterpStringBegin then
		return parseInterpString()
	elseif k == ReservedNil then
		advance()
		return addNode(ExprConstantNil, 0, 0, sOff, eOff, sLine)
	elseif k == ReservedTrue then
		advance()
		return addNode(ExprConstantBool, 1, 0, sOff, eOff, sLine)
	elseif k == ReservedFalse then
		advance()
		return addNode(ExprConstantBool, 0, 0, sOff, eOff, sLine)
	elseif k == Dot3 then
		advance()
		return addNode(ExprVarargs, 0, 0, sOff, eOff, sLine)
	elseif k == OpenBrace then
		return parseTableCtor()
	elseif k == ReservedFunction then
		advance()
		return parseFunctionBody(false, sOff, sLine, 0, false, false, false)
	elseif k == ReservedIf then
		return parseIfExpr()
	elseif k == OpenParen then
		advance()
		local inn = parseExpr(0)
		expect(CloseParen)
		local res = addNode(ExprGroup, inn, 0, sOff, prevEnd, sLine)
		local nk = tKind
		return if nk < 320 and buffer.readu8(SUFFIX_START, nk) ~= 0
			then parsePrimarySuffix(sOff, sLine, res, false)
			else res
	elseif k == Name then
		local sym = tSym
		advance()
		local res = parseIdentExpr(sym, sOff, eOff, sLine)
		local nk = tKind
		return if nk < 320 and buffer.readu8(SUFFIX_START, nk) ~= 0
			then parsePrimarySuffix(sOff, sLine, res, false)
			else res
	end
	return bail()
end

function parseExpr(minPrec: number?): number
	enterRec()
	local sOff, sLine = tStart, tLine
	local k = tKind
	local res: number
	if k == ReservedNot or k == Minus or k == Hash then
		local uk = if k == ReservedNot then ExprUnaryNot elseif k == Minus then ExprUnaryMinus else ExprUnaryLen
		advance()
		local sub = parseExpr(8)
		res = addNode(uk, sub, 0, sOff, prevEnd, sLine)
	elseif k == Name then
		local sym, eOff = tSym, tEnd
		advance()
		res = parseIdentExpr(sym, sOff, eOff, sLine)
		local nk = tKind
		if nk < 320 and buffer.readu8(SUFFIX_START, nk) ~= 0 then
			res = parsePrimarySuffix(sOff, sLine, res, false)
		end
		if tKind == DoubleColon then
			advance()
			hasRuntimeAnn = true
			local ann = parseType(false)
			res = addNode(ExprTypeAssertion, res, ann, sOff, prevEnd, sLine)
		end
	elseif k == Number then
		local v, eOff = tNum, tEnd
		advance()
		numCount += 1
		numbers[numCount] = v
		res = addNode(ExprConstantNumber, numCount, 0, sOff, eOff, sLine)
		if tKind == DoubleColon then
			advance()
			hasRuntimeAnn = true
			local ann = parseType(false)
			res = addNode(ExprTypeAssertion, res, ann, sOff, prevEnd, sLine)
		end
	else
		res = parseSimpleExpr()
		if tKind == DoubleColon then
			advance()
			hasRuntimeAnn = true
			local ann = parseType(false)
			res = addNode(ExprTypeAssertion, res, ann, sOff, prevEnd, sLine)
		end
	end

	local mp = minPrec or 0
	while true do
		local tok = tKind
		local lp = if tok < 320 then buffer.readu8(BIN_LEFT, tok) else 0
		if lp <= mp then
			if tok == Ampersand or tok == Pipe or tok == 33 then
				bail() -- confusable operator diagnostic via lossless parser
			end
			break
		end
		local rp = buffer.readu8(BIN_RIGHT, tok)
		local bk = buffer.readu8(BIN_KIND, tok)
		advance()
		local rhs = parseExpr(rp)
		res = addNode(bk, res, rhs, sOff, prevEnd, sLine)
	end
	recDepth -= 1
	return res
end

-- ---- Function Body & Attributes ----

local function parseAttributes(): (boolean, boolean, boolean)
	local isNative, isNoInline, isChecked = false, false, false
	while tKind == Attribute or tKind == AttributeOpen do
		if tKind == Attribute then
			local name = strings[tSym]
			if name == "native" then
				isNative = true
			elseif name == "checked" then
				isChecked = true
			elseif name == "noinline" then
				isNoInline = true
			elseif name == "deprecated" then
				-- valid built-in attribute
			else
				bail() -- unknown attribute diagnostic via lossless parser
			end
			advance()
		else
			if not allowGenericAttrs then
				bail()
			end
			advance()
			while tKind ~= CloseBracket do
				if tKind ~= Name then
					bail()
				end
				local name = strings[tSym]
				if name == "native" then
					isNative = true
				elseif name == "checked" then
					isChecked = true
				elseif name == "noinline" then
					isNoInline = true
				end
				advance()
				if tKind == OpenParen then
					-- Attribute params (e.g. @[deprecated{...}] or @[foo(...)])
					advance()
					while tKind ~= CloseParen do
						parseExpr(0)
						if tKind == Comma then
							advance()
						else
							break
						end
					end
					expect(CloseParen)
				elseif tKind == OpenBrace then
					parseTableCtor()
				elseif tKind == QuotedString or tKind == RawString then
					advance()
				end
				if tKind == Comma then
					advance()
				else
					break
				end
			end
			expect(CloseBracket)
		end
	end
	return isNative, isNoInline, isChecked
end

function parseFunctionBody(
	hasSelf: boolean,
	sOff: number,
	sLine: number,
	dbgSym: number,
	isNative: boolean,
	isNoInline: boolean,
	isChecked: boolean
): number
	enterRec()
	local oldFuncDepth = funcDepth
	local oldLoopDepth = loopDepth
	local mark = scopeTop
	funcDepth = oldFuncDepth + 1
	loopDepth = 0

	local generics = parseGenericList(false)
	expect(OpenParen)

	local selfLid = 0
	if hasSelf then
		selfLid = bindLocal(internStr("self"), sOff, sOff, sLine, 0, 4)
		activateLocal(selfLid)
	end

	local argsBase = scratchTop
	local isVararg = false
	if tKind ~= CloseParen then
		while true do
			if tKind == Dot3 then
				isVararg = true
				advance()
				if tKind == Colon then
					advance()
					if tKind == Name and peekKind() == Dot3 then
						advance()
						advance()
					else
						parseType(false)
					end
				end
				break
			elseif tKind == Name then
				local pSym, ps, pe, pl = tSym, tStart, tEnd, tLine
				advance()
				local ann = 0
				if tKind == Colon then
					advance()
					ann = parseType(false)
				end
				local lid = bindLocal(pSym, ps, pe, pl, ann, 4)
				activateLocal(lid)
				scratchTop += 1
				scratch[scratchTop] = lid
				if tKind == Comma then
					advance()
				else
					break
				end
			else
				bail()
			end
		end
	end
	local argsList = commitList(argsBase)
	expect(CloseParen)

	local retAnn = 0
	if tKind == Colon then
		advance()
		hasRuntimeAnn = true
		retAnn = parseTypePack()
	end

	local body = parseBlock()
	local endOff, endLine = tEnd, tLine
	expect(ReservedEnd)

	popScope(mark)
	funcDepth = oldFuncDepth
	loopDepth = oldLoopDepth

	funcCount += 1
	local fid = funcCount
	tree.functions[fid] = {
		native = isNative,
		noInline = isNoInline,
		checked = isChecked,
		vararg = isVararg,
		self = selfLid,
		args = argsList,
		generics = generics,
		returnAnnotation = retAnn,
		functionDepth = oldFuncDepth + 1,
		debugname = dbgSym,
		startLine = sLine,
		endLine = endLine,
	}
	recDepth -= 1
	return addNode(ExprFunction, body, fid, sOff, endOff, sLine)
end

-- ---- Statement Parsing ----

local function parseLocalStat(sOff: number, sLine: number, isConst: boolean): number
	if tKind == ReservedFunction then
		advance()
		if tKind ~= Name then
			bail()
		end
		local fSym, fs, fe, fl = tSym, tStart, tEnd, tLine
		advance()
		local lid = bindLocal(fSym, fs, fe, fl, 0, if isConst then 1 else 0)
		activateLocal(lid)
		local fn = parseFunctionBody(false, sOff, sLine, fSym, false, false, false)
		return addNode(StatLocalFunction, lid, fn, sOff, prevEnd, sLine)
	end
	local varsBase = scratchTop
	local fl = if isConst then 1 else 0
	while true do
		if tKind ~= Name then
			bail()
		end
		local vSym, vs, ve, vl = tSym, tStart, tEnd, tLine
		advance()
		local ann = 0
		if tKind == Colon then
			advance()
			ann = parseType(false)
		end
		local lid = bindLocal(vSym, vs, ve, vl, ann, fl)
		scratchTop += 1
		scratch[scratchTop] = lid
		if tKind == Comma then
			advance()
		else
			break
		end
	end
	local varCount = scratchTop - varsBase
	local varsList = commitList(varsBase)
	local valsList = 1
	if tKind == Equals then
		advance()
		local valsBase = scratchTop
		while true do
			scratchTop += 1
			scratch[scratchTop] = parseExpr(0)
			if tKind == Comma then
				advance()
			else
				break
			end
		end
		valsList = commitList(valsBase)
	elseif isConst then
		bail() -- Missing initializer in const declaration
	end
	-- Activate locals AFTER evaluating initializer expressions!
	for i = 1, varCount do
		activateLocal(lists[varsList + i])
	end
	return addNode(StatLocal, varsList, valsList, sOff, prevEnd, sLine)
end

local function parseIfStat(sOff: number, sLine: number): number
	if tKind == ReservedLocal then
		bail()
	end
	local cond = parseExpr(0)
	expect(ReservedThen)
	local thenBody = parseBlock()
	local elseBody = 0
	if tKind == ReservedElseif then
		local es, el = tStart, tLine
		advance()
		elseBody = parseIfStat(es, el)
	elseif tKind == ReservedElse then
		advance()
		elseBody = parseBlock()
		expect(ReservedEnd)
	else
		expect(ReservedEnd)
	end
	return addNode2(StatIf, cond, thenBody, elseBody, 0, 0, sOff, prevEnd, sLine)
end

local function parseForStat(sOff: number, sLine: number): number
	if tKind ~= Name then
		bail()
	end
	local vSym, vs, ve, vl = tSym, tStart, tEnd, tLine
	advance()
	local ann = 0
	if tKind == Colon then
		advance()
		ann = parseType(false)
	end
	local mark = scopeTop
	if tKind == Equals then
		-- Numeric for
		advance()
		local fromEx = parseExpr(0)
		expect(Comma)
		local toEx = parseExpr(0)
		local stepEx = 0
		if tKind == Comma then
			advance()
			stepEx = parseExpr(0)
		end
		expect(ReservedDo)
		loopDepth += 1
		local lid = bindLocal(vSym, vs, ve, vl, ann, 0)
		activateLocal(lid)
		local body = parseBlock()
		expect(ReservedEnd)
		loopDepth -= 1
		popScope(mark)
		return addNode2(StatFor, lid, fromEx, toEx, stepEx, body, sOff, prevEnd, sLine)
	else
		-- Generic for-in
		local varsBase = scratchTop
		scratchTop += 1
		scratch[scratchTop] = bindLocal(vSym, vs, ve, vl, ann, 0)
		while tKind == Comma do
			advance()
			if tKind ~= Name then
				bail()
			end
			local ns, nso, neo, nl = tSym, tStart, tEnd, tLine
			advance()
			local nAnn = 0
			if tKind == Colon then
				advance()
				nAnn = parseType(false)
			end
			scratchTop += 1
			scratch[scratchTop] = bindLocal(ns, nso, neo, nl, nAnn, 0)
		end
		local varCount = scratchTop - varsBase
		local varsList = commitList(varsBase)
		expect(ReservedIn)
		local valsBase = scratchTop
		while true do
			scratchTop += 1
			scratch[scratchTop] = parseExpr(0)
			if tKind == Comma then
				advance()
			else
				break
			end
		end
		local valsList = commitList(valsBase)
		expect(ReservedDo)
		loopDepth += 1
		for i = 1, varCount do
			local lid = lists[varsList + i]
			lLoopDepth[lid] = loopDepth
			activateLocal(lid)
		end
		local body = parseBlock()
		expect(ReservedEnd)
		loopDepth -= 1
		popScope(mark)
		return addNode2(StatForIn, varsList, valsList, body, 0, 0, sOff, prevEnd, sLine)
	end
end

local function parseTypeAliasStat(sOff: number, sLine: number, exported: boolean): number
	if tKind ~= Name then
		bail()
	end
	local nameSym = tSym
	advance()
	local generics = parseGenericList(true)
	expect(Equals)
	local ty = parseType(false)
	if exported then
		hasTypeExports = true
	end
	aliasCount += 1
	local aid = aliasCount
	tree.aliases[aid] = {
		name = nameSym,
		generics = generics,
		type = ty,
		exported = exported,
	}
	return addNode(StatTypeAlias, aid, 0, sOff, prevEnd, sLine)
end

local function parseTypeFunctionStat(sOff: number, sLine: number, exported: boolean): number
	if not allowTypeFuncs then
		bail()
	end
	advance() -- consume `function`
	if tKind ~= Name then
		bail()
	end
	local nameSym = tSym
	advance()
	local fn = parseFunctionBody(false, sOff, sLine, nameSym, false, false, false)
	if exported then
		hasTypeExports = true
	end
	return addNode(StatTypeFunction, fn, if exported then 1 else 0, sOff, prevEnd, sLine)
end

local function isValidLValue(id: number): boolean
	local k = nodes[id].x
	return k == ExprLocal or k == ExprGlobal or k == ExprIndexName or k == ExprIndexExpr
end

local function parseStatement(): (number, boolean)
	local k = tKind
	local sOff, eOff, sLine = tStart, tEnd, tLine

	if k == ReservedLocal then
		advance()
		return parseLocalStat(sOff, sLine, false), false
	elseif k == ReservedIf then
		advance()
		return parseIfStat(sOff, sLine), false
	elseif k == ReservedFor then
		advance()
		return parseForStat(sOff, sLine), false
	elseif k == ReservedReturn then
		advance()
		local base = scratchTop
		if
			tKind ~= Eof
			and tKind ~= ReservedEnd
			and tKind ~= ReservedElse
			and tKind ~= ReservedElseif
			and tKind ~= ReservedUntil
			and tKind ~= Semicolon
		then
			while true do
				scratchTop += 1
				scratch[scratchTop] = parseExpr(0)
				if tKind == Comma then
					advance()
				else
					break
				end
			end
		end
		if tKind == Semicolon then
			advance()
		end
		return addNode(StatReturn, commitList(base), 0, sOff, prevEnd, sLine), true
	elseif k == ReservedWhile then
		advance()
		if tKind == ReservedLocal then
			bail()
		end
		local cond = parseExpr(0)
		expect(ReservedDo)
		loopDepth += 1
		local body = parseBlock()
		expect(ReservedEnd)
		loopDepth -= 1
		return addNode2(StatWhile, cond, body, 0, 0, 0, sOff, prevEnd, sLine), false
	elseif k == ReservedRepeat then
		advance()
		loopDepth += 1
		local mark = scopeTop
		local body = parseBlock(true)
		expect(ReservedUntil)
		local cond = parseExpr(0)
		popScope(mark)
		loopDepth -= 1
		return addNode(StatRepeat, cond, body, sOff, prevEnd, sLine), false
	elseif k == ReservedDo then
		advance()
		local body = parseBlock()
		expect(ReservedEnd)
		return body, false
	elseif k == ReservedBreak then
		if loopDepth == 0 then
			bail()
		end
		advance()
		return addNode(StatBreak, 0, 0, sOff, eOff, sLine), true
	elseif k == ReservedFunction then
		advance()
		if tKind ~= Name then
			bail()
		end
		local fSym, fs, fe, fl = tSym, tStart, tEnd, tLine
		advance()
		local nameExpr = parseIdentExpr(fSym, fs, fe, fl)
		local dbgSym = fSym
		while tKind == Dot do
			advance()
			if tKind ~= Name then
				bail()
			end
			local ps, pe = tStart, tEnd
			dbgSym = tSym
			advance()
			nameExpr = addNode2(ExprIndexName, nameExpr, dbgSym, ps, pe, 0, fs, pe, fl)
		end
		local hasSelf = false
		if tKind == Colon then
			hasSelf = true
			advance()
			if tKind ~= Name then
				bail()
			end
			local ps, pe = tStart, tEnd
			dbgSym = tSym
			advance()
			nameExpr = addNode2(ExprIndexName, nameExpr, dbgSym, ps, pe, 0, fs, pe, fl)
		end
		local fn = parseFunctionBody(hasSelf, sOff, sLine, dbgSym, false, false, false)
		return addNode(StatFunction, nameExpr, fn, sOff, prevEnd, sLine), false
	elseif k == Attribute or k == AttributeOpen then
		local isNat, isNoInl, isChk = parseAttributes()
		if tKind == ReservedLocal then
			advance()
			expect(ReservedFunction)
			if tKind ~= Name then
				bail()
			end
			local fSym, fs, fe, fl = tSym, tStart, tEnd, tLine
			advance()
			local lid = bindLocal(fSym, fs, fe, fl, 0, 0)
			activateLocal(lid)
			local fn = parseFunctionBody(false, sOff, sLine, fSym, isNat, isNoInl, isChk)
			return addNode(StatLocalFunction, lid, fn, sOff, prevEnd, sLine), false
		elseif tKind == ReservedFunction then
			advance()
			if tKind ~= Name then
				bail()
			end
			local fSym, fs, fe, fl = tSym, tStart, tEnd, tLine
			advance()
			local nameExpr = parseIdentExpr(fSym, fs, fe, fl)
			local dbgSym = fSym
			while tKind == Dot do
				advance()
				if tKind ~= Name then
					bail()
				end
				local ps, pe = tStart, tEnd
				dbgSym = tSym
				advance()
				nameExpr = addNode2(ExprIndexName, nameExpr, dbgSym, ps, pe, 0, fs, pe, fl)
			end
			local hasSelf = false
			if tKind == Colon then
				hasSelf = true
				advance()
				if tKind ~= Name then
					bail()
				end
				local ps, pe = tStart, tEnd
				dbgSym = tSym
				advance()
				nameExpr = addNode2(ExprIndexName, nameExpr, dbgSym, ps, pe, 0, fs, pe, fl)
			end
			local fn = parseFunctionBody(hasSelf, sOff, sLine, dbgSym, isNat, isNoInl, isChk)
			return addNode(StatFunction, nameExpr, fn, sOff, prevEnd, sLine), false
		else
			bail()
		end
	elseif k == Name then
		local name = strings[tSym]
		if name == "continue" then
			local pk = peekKind()
			if
				pk == Eof
				or pk == ReservedEnd
				or pk == ReservedElse
				or pk == ReservedElseif
				or pk == ReservedUntil
				or pk == Semicolon
				or pk == Name
				or (pk >= ReservedAnd and pk <= ReservedWhile and pk ~= ReservedAnd and pk ~= ReservedOr)
				or pk == Attribute
				or pk == AttributeOpen
			then
				if loopDepth == 0 then
					bail()
				end
				advance()
				return addNode(StatContinue, 0, 0, sOff, eOff, sLine), true
			end
		elseif name == "type" then
			local pk = peekKind()
			if pk == Name then
				advance()
				return parseTypeAliasStat(sOff, sLine, false), false
			elseif pk == ReservedFunction then
				advance()
				return parseTypeFunctionStat(sOff, sLine, false), false
			end
		elseif name == "export" then
			local pk = peekKind()
			if pk == Name then
				advance()
				if strings[tSym] == "type" then
					local pk2 = peekKind()
					if pk2 == Name then
						advance()
						return parseTypeAliasStat(sOff, sLine, true), false
					elseif pk2 == ReservedFunction then
						advance()
						return parseTypeFunctionStat(sOff, sLine, true), false
					end
				end
				bail() -- export local/class/function -> fallback to lossless parser
			elseif pk == ReservedFunction or pk == ReservedLocal then
				bail()
			end
		elseif name == "const" and allowConst then
			local pk = peekKind()
			if pk == Name or pk == ReservedFunction then
				advance()
				return parseLocalStat(sOff, sLine, true), false
			end
		elseif name == "class" or name == "open" or name == "declare" then
			local pk = peekKind()
			if pk == Name or pk == ReservedFunction then
				bail() -- class/declare -> fallback to lossless parser
			end
		end
	end

	-- Expression statement, assignment, or compound assignment
	local lhs: number
	if tKind == Name then
		local sym = tSym
		advance()
		lhs = parseIdentExpr(sym, sOff, eOff, sLine)
		local nk = tKind
		if nk < 320 and buffer.readu8(SUFFIX_START, nk) ~= 0 then
			lhs = parsePrimarySuffix(sOff, sLine, lhs, true)
		end
	elseif tKind == OpenParen then
		advance()
		local inn = parseExpr(0)
		expect(CloseParen)
		lhs = addNode(ExprGroup, inn, 0, sOff, prevEnd, sLine)
		local nk = tKind
		if nk < 320 and buffer.readu8(SUFFIX_START, nk) ~= 0 then
			lhs = parsePrimarySuffix(sOff, sLine, lhs, true)
		end
	else
		bail()
	end

	if tKind == Equals or tKind == Comma then
		if not isValidLValue(lhs) then
			bail()
		end
		local varsBase = scratchTop
		scratchTop += 1
		scratch[scratchTop] = lhs
		while tKind == Comma do
			advance()
			local vs, vl = tStart, tLine
			local v: number
			if tKind == Name then
				local sym, ve = tSym, tEnd
				advance()
				v = parseIdentExpr(sym, vs, ve, vl)
				local nk = tKind
				if nk < 320 and buffer.readu8(SUFFIX_START, nk) ~= 0 then
					v = parsePrimarySuffix(vs, vl, v, true)
				end
			elseif tKind == OpenParen then
				advance()
				local inn = parseExpr(0)
				expect(CloseParen)
				v = addNode(ExprGroup, inn, 0, vs, prevEnd, vl)
				local nk = tKind
				if nk < 320 and buffer.readu8(SUFFIX_START, nk) ~= 0 then
					v = parsePrimarySuffix(vs, vl, v, true)
				end
			else
				bail()
			end
			if not isValidLValue(v) then
				bail()
			end
			scratchTop += 1
			scratch[scratchTop] = v
		end
		local varsList = commitList(varsBase)
		expect(Equals)
		local valsBase = scratchTop
		while true do
			scratchTop += 1
			scratch[scratchTop] = parseExpr(0)
			if tKind == Comma then
				advance()
			else
				break
			end
		end
		return addNode(StatAssign, varsList, commitList(valsBase), sOff, prevEnd, sLine), false
	elseif tKind >= AddAssign and tKind <= ConcatAssign then
		if not isValidLValue(lhs) then
			bail()
		end
		local ck = StatCompoundAdd + (tKind - AddAssign)
		advance()
		local rhs = parseExpr(0)
		return addNode(ck, lhs, rhs, sOff, prevEnd, sLine), false
	else
		local lk = nodes[lhs].x
		if lk ~= ExprCall and lk ~= ExprMethodCall and lk ~= ExprTableCall then
			bail()
		end
		return addNode(StatExpr, lhs, 0, sOff, prevEnd, sLine), false
	end
end

function parseBlock(keepScope: boolean?): number
	enterRec()
	local sOff, sLine = prevEnd, prevLine
	local mark = scopeTop
	blockDepth += 1
	local base = scratchTop
	while true do
		local k = tKind
		if k == Eof or k == ReservedEnd or k == ReservedElse or k == ReservedElseif or k == ReservedUntil then
			break
		end
		local st, isLast = parseStatement()
		scratchTop += 1
		scratch[scratchTop] = st
		if tKind == Semicolon then
			advance()
			local sl = locs[st]
			locs[st] = vector.create(sl.x, prevEnd, sl.z)
		end
		if isLast then
			break
		end
	end
	local statsList = commitList(base)
	blockDepth -= 1
	if not keepScope then
		popScope(mark)
	end
	recDepth -= 1
	return addNode(StatBlock, statsList, 0, sOff, tStart, sLine)
end

local function parseInternal(
	source: string,
	flags: { [string]: any }?,
	recursionLimit: number?,
	dst: CompileTree?
): CompileTree
	tree = dst or tree
	CompileSyntax.resetTree(tree, source)
	nodes = tree.nodes
	locs = tree.locations
	lists = tree.lists
	strings = tree.strings
	numbers = tree.numbers
	lName = tree.localName
	lDepth = tree.localDepth
	lLoopDepth = tree.localLoopDepth
	lShadow = tree.localShadow
	lAnn = tree.localAnn
	lFlags = tree.localFlags
	lLoc = tree.localLoc

	CompileLexer.reset(source, strings, tree.stringByName, tree.lineStarts, tree.hotcomments)

	nodeCount = 0
	listTop = 1
	numCount = 0
	localCount = 0
	funcCount = 0
	aliasCount = 0
	hasAhead = false
	tKind = 0
	tStart = 0
	tEnd = 0
	tLine = 0
	tEndLine = 0
	tSym = 0
	tNum = 0
	tNumValid = true
	tStr = ""
	prevEnd = 0
	prevLine = 0
	scopeTop = 0
	scratchTop = 0
	funcDepth = 0
	loopDepth = 0
	blockDepth = 0
	recDepth = 0
	recLimit = recursionLimit or 1000
	hasRuntimeAnn = false
	hasTypeExports = false

	allowConst = true
	allowExplicitTypeInst = flags == nil or flags.LuauExplicitTypeInstantiationSyntax ~= false
	allowGenericAttrs = flags == nil or flags.LuauAttributeSyntaxFunParams ~= false
	allowTypeFuncs = flags == nil or flags.LuauTypeFunctions ~= false

	advance()
	local root = parseBlock()
	if tKind ~= Eof then
		bail()
	end
	if localCount > 128 then
		nameToLocal = {}
	end

	tree.root = root
	tree.nodeCount = nodeCount
	tree.listTop = listTop
	tree.stringCount = CompileLexer.getStringCount()
	tree.numberCount = numCount
	tree.localCount = localCount
	tree.funcCount = funcCount
	tree.aliasCount = aliasCount
	tree.classCount = 0
	tree.hasRuntimeAnnotations = hasRuntimeAnn
	tree.hasClasses = false
	tree.hasTypeExports = hasTypeExports
	return tree
end

local function tryParse(
	source: string,
	flags: { [string]: any }?,
	recursionLimit: number?,
	dst: CompileTree?
): CompileTree?
	local ok, res = pcall(parseInternal, source, flags, recursionLimit, dst)
	if ok then
		return res
	end
	if scopeTop > 0 then
		popScope(0)
	end
	if localCount > 128 then
		nameToLocal = {}
	else
		table.clear(nameToLocal)
	end
	if res == FALLBACK_SIGNAL then
		return nil
	end
	error(res, 0)
end

return table.freeze({
	tryParse = tryParse,
})
