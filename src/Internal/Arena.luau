--!strict
--!optimize 2
--!native
-- Numeric result-local IDs, fixed-shape records, flat child-list storage.
local Types = require("../Types")
local Arena = {}
Arena.__index = Arena
export type KindMap = {
	AstAttr: number,
	AstExprGroup: number,
	AstExprConstantNil: number,
	AstExprConstantBool: number,
	AstExprConstantNumber: number,
	AstExprConstantString: number,
	AstExprLocal: number,
	AstExprGlobal: number,
	AstExprVarargs: number,
	AstExprCall: number,
	AstExprIndexName: number,
	AstExprIndexExpr: number,
	AstExprFunction: number,
	AstExprTable: number,
	AstExprUnary: number,
	AstExprBinary: number,
	AstExprTypeAssertion: number,
	AstExprIfElse: number,
	AstExprInterpString: number,
	AstExprError: number,
	AstExprInstantiate: number,
	AstStatBlock: number,
	AstStatIf: number,
	AstStatWhile: number,
	AstStatRepeat: number,
	AstStatBreak: number,
	AstStatContinue: number,
	AstStatReturn: number,
	AstStatExpr: number,
	AstStatLocal: number,
	AstStatFor: number,
	AstStatForIn: number,
	AstStatAssign: number,
	AstStatCompoundAssign: number,
	AstStatFunction: number,
	AstStatLocalFunction: number,
	AstStatTypeAlias: number,
	AstStatTypeFunction: number,
	AstStatDeclareGlobal: number,
	AstStatDeclareFunction: number,
	AstStatDeclareExternType: number,
	AstStatClass: number,
	AstStatError: number,
	AstGenericType: number,
	AstGenericTypePack: number,
	AstTypeReference: number,
	AstTypeTable: number,
	AstTypeFunction: number,
	AstTypeTypeof: number,
	AstTypeOptional: number,
	AstTypeUnion: number,
	AstTypeIntersection: number,
	AstTypeError: number,
	AstTypeSingletonBool: number,
	AstTypeSingletonString: number,
	AstTypeGroup: number,
	AstTypePackExplicit: number,
	AstTypePackVariadic: number,
	AstTypePackGeneric: number,
	AstTableProp: number,
	AstTableIndexer: number,
	AstArgumentName: number,
	AstDeclaredExternTypeProperty: number,
	AstClassProperty: number,
	AstClassMethod: number,
}
local Kinds: KindMap = table.freeze({
	AstAttr = 1,
	AstExprGroup = 2,
	AstExprConstantNil = 3,
	AstExprConstantBool = 4,
	AstExprConstantNumber = 5,
	AstExprConstantString = 6,
	AstExprLocal = 7,
	AstExprGlobal = 8,
	AstExprVarargs = 9,
	AstExprCall = 10,
	AstExprIndexName = 11,
	AstExprIndexExpr = 12,
	AstExprFunction = 13,
	AstExprTable = 14,
	AstExprUnary = 15,
	AstExprBinary = 16,
	AstExprTypeAssertion = 17,
	AstExprIfElse = 18,
	AstExprInterpString = 19,
	AstExprError = 20,
	AstExprInstantiate = 21,
	AstStatBlock = 22,
	AstStatIf = 23,
	AstStatWhile = 24,
	AstStatRepeat = 25,
	AstStatBreak = 26,
	AstStatContinue = 27,
	AstStatReturn = 28,
	AstStatExpr = 29,
	AstStatLocal = 30,
	AstStatFor = 31,
	AstStatForIn = 32,
	AstStatAssign = 33,
	AstStatCompoundAssign = 34,
	AstStatFunction = 35,
	AstStatLocalFunction = 36,
	AstStatTypeAlias = 37,
	AstStatTypeFunction = 38,
	AstStatDeclareGlobal = 39,
	AstStatDeclareFunction = 40,
	AstStatDeclareExternType = 41,
	AstStatClass = 42,
	AstStatError = 43,
	AstGenericType = 44,
	AstGenericTypePack = 45,
	AstTypeReference = 46,
	AstTypeTable = 47,
	AstTypeFunction = 48,
	AstTypeTypeof = 49,
	AstTypeOptional = 50,
	AstTypeUnion = 51,
	AstTypeIntersection = 52,
	AstTypeError = 53,
	AstTypeSingletonBool = 54,
	AstTypeSingletonString = 55,
	AstTypeGroup = 56,
	AstTypePackExplicit = 57,
	AstTypePackVariadic = 58,
	AstTypePackGeneric = 59,
	AstTableProp = 60,
	AstTableIndexer = 61,
	AstArgumentName = 62,
	AstDeclaredExternTypeProperty = 63,
	AstClassProperty = 64,
	AstClassMethod = 65,
}) :: KindMap
local kindNames: { string } = table.create(65, "")
for name, id in (Kinds :: any) :: { [string]: number } do
	kindNames[id] = name
end
table.freeze(kindNames)
export type ArenaImpl = Types.Arena & {
	nodeCount: number,
	numLists: number,
	listValueCount: number,
	bindingCount: number,
	symbolMap: { [string]: number }?,
	add: (self: ArenaImpl, node: any) -> number,
	reset: (self: ArenaImpl, symbols: { string }, symbolMap: { [string]: number }?) -> ArenaImpl,
	list: (self: ArenaImpl, items: { any }) -> number,
	list1: (self: ArenaImpl, item: any) -> number,
	listFromRange: (self: ArenaImpl, scratch: { any }, startIdx: number, count: number) -> number,
}
Arena.Kinds = Kinds
Arena.kindNames = kindNames
Arena.kindIds = (Kinds :: any) :: { [string]: number }
function Arena.new(symbols: { string }?, sourceBytes: number?, symbolMap: { [string]: number }?): ArenaImpl
	local est = if sourceBytes and sourceBytes > 256 then math.min(131072, math.ceil(sourceBytes * 0.3)) else 32
	local estLists = math.max(16, bit32.rshift(est, 1))
	return (
		setmetatable({
			nodes = table.create(est),
			kinds = table.create(est),
			starts = table.create(est),
			finishes = table.create(est),
			hasTypeAnnotations = false,
			hasClasses = false,
			nodeCount = 0,
			listFirsts = table.create(estLists),
			listCounts = table.create(estLists),
			numLists = 0,
			listValues = table.create(est),
			listValueCount = 0,
			bindings = table.create(math.max(16, bit32.rshift(est, 2))),
			bindingCount = 0,
			symbols = symbols or {},
			symbolMap = symbolMap,
		}, Arena) :: any
	) :: ArenaImpl
end
function Arena.reset(self: ArenaImpl, symbols: { string }, symbolMap: { [string]: number }?): ArenaImpl
	table.clear(self.nodes)
	table.clear(self.kinds)
	table.clear(self.starts)
	table.clear(self.finishes)
	table.clear(self.listFirsts)
	table.clear(self.listCounts)
	table.clear(self.listValues)
	table.clear(self.bindings)
	self.hasTypeAnnotations = false
	self.hasClasses = false
	self.nodeCount = 0
	self.numLists = 0
	self.listValueCount = 0
	self.bindingCount = 0
	self.symbols = symbols
	self.symbolMap = symbolMap
	return self
end
function Arena.add(self: ArenaImpl, node: any): number
	local id = self.nodeCount + 1
	self.nodeCount = id
	self.nodes[id], self.kinds[id], self.starts[id], self.finishes[id] =
		node, node.kind, node.start or 0, node.finish or 0
	return id
end
function Arena.kind(self: Types.Arena, id: number): number
	return if id == 0 then 0 else self.kinds[id] or 0
end
function Arena.kindName(self: Types.Arena, id: number): string
	return if id ~= 0 and self.kinds[id] then kindNames[self.kinds[id]] or "" else ""
end
function Arena.list1(self: ArenaImpl, item: any): number
	local first, id = self.listValueCount + 1, self.numLists + 1
	self.listValueCount, self.numLists = first, id
	self.listValues[first], self.listFirsts[id], self.listCounts[id] = item, first, 1
	return id
end
function Arena.listFromRange(self: ArenaImpl, scratch: { any }, startIdx: number, count: number): number
	if count <= 0 then
		return 0
	end
	local values, first, id = self.listValues, self.listValueCount + 1, self.numLists + 1
	self.listValueCount, self.numLists = first + count - 1, id
	if count == 1 then
		values[first] = scratch[startIdx]
	else
		table.move(scratch, startIdx, startIdx + count - 1, first, values)
	end
	self.listFirsts[id], self.listCounts[id] = first, count
	return id
end
function Arena.list(self: ArenaImpl, items: { any }): number
	local n = #items
	return if n == 0 then 0 elseif n == 1 then Arena.list1(self, items[1]) else Arena.listFromRange(self, items, 1, n)
end
function Arena.listCount(self: Types.Arena, id: number): number
	return if type(id) == "number" and id > 0 then self.listCounts[id] or 0 else 0
end
function Arena.listAt(self: Types.Arena, id: number, index: number): any
	local count = if type(id) == "number" and id > 0 then self.listCounts[id] else nil
	return if count and index >= 1 and index <= count then self.listValues[self.listFirsts[id] + index - 1] else nil
end
function Arena.listItems(self: Types.Arena, id: number): { any }
	local n = if type(id) == "number" and id > 0 then self.listCounts[id] else nil
	return if n and n > 0
		then table.move(self.listValues, self.listFirsts[id], self.listFirsts[id] + n - 1, 1, table.create(n))
		else {}
end
return table.freeze(Arena)
