--!strict
--!optimize 2
--[[
Optional AST table materialization and semantic printing (`Ouro.Ast`).
[Open Documentation](https://ouro.kohl.gg/guide/pipeline/parsing)
]]

local Arena = require("./Internal/Arena")
local CallerError = require("./Internal/CallerError")
local Schema = require("./Internal/Schema")
local Types = require("./Types")
CallerError.registerSource()
local K, kindNames = Arena.Kinds, Arena.kindNames
--- @ignore
type AstTable = Types.AstTable
--- @ignore
type PrintOptions = Types.PrintOptions
--- @ignore
type AstPrinterModule = typeof(require("./Internal/AstPrinter"))
local cachedPrinter: AstPrinterModule? = nil
local ACCESS_NAMES: { [number]: string } = { [1] = "read", [2] = "write", [3] = "readwrite" }
local ITEM_KINDS: { [string]: string } = { List = "item", Record = "record", General = "general" }
local visitNode: (ctx: any, id: number) -> any
local function materializeBinding(ctx: any, id: number): AstTable?
	if id == 0 then
		return nil
	end
	local cached = ctx.bindings[id]
	if cached then
		return cached
	end
	local node = ctx.arenaBindings[id]
	local out: AstTable = {
		type = "AstLocal",
		name = ctx.symbols[node.name],
		start = node.start,
		finish = node.finish,
		isConst = node.isConst == true,
		isExported = node.isExported == true,
		functionDepth = node.functionDepth,
		loopDepth = node.loopDepth,
		scopeDepth = node.scopeDepth,
	}
	ctx.bindings[id] = out
	if node.annotation ~= 0 then
		out.luauType = visitNode(ctx, node.annotation)
	end
	return out
end
local function mapList(ctx: any, id: number?, fn: (any, number) -> any, zeroValue: any?): { any }
	if not id or id == 0 then
		return {}
	end
	local count, first, values = ctx.listCounts[id], ctx.listFirsts[id], ctx.listValues
	local out = table.create(count)
	for i = 1, count do
		local v = values[first + i - 1]
		out[i] = if v == 0 and zeroValue ~= nil then zeroValue else fn(ctx, v)
	end
	return out
end
local function finalizeNode(node: any, kindId: number, out: AstTable)
	if node.nameStart ~= nil then
		out.nameStart, out.nameFinish = node.nameStart, node.nameFinish
	end
	if kindId == K.AstStatIf then
		out.hasThen = node.hasThen == true
	elseif kindId == K.AstExprLocal then
		out.upvalue = node.upvalue == true
	elseif kindId == K.AstExprConstantNumber then
		out.parseResult = node.parseResult or "Ok"
	elseif kindId == K.AstExprIndexName then
		out.indexStart, out.indexFinish, out.privateAccess =
			node.indexStart, node.indexFinish, node.privateAccess == true
	elseif kindId == K.AstExprCall then
		out.argStart, out.argFinish = node.argStart, node.argFinish
	elseif kindId == K.AstStatLocal then
		out.isConst, out.isExported = node.isConst == true, node.isExported == true
	elseif kindId == K.AstStatLocalFunction then
		out.isConst, out.constKeywordBegin = node.isConst == true, node.constKeywordBegin
	elseif kindId == K.AstTableProp or kindId == K.AstTableIndexer then
		out.access, out.accessStart = ACCESS_NAMES[node.access] or "readwrite", node.accessStart
	elseif kindId == K.AstTypeReference then
		out.hasParameterList = node.hasParameterList == true
		if node.prefix and node.prefix ~= 0 then
			out.prefixStart, out.prefixFinish = node.prefixStart, node.prefixFinish
		end
	elseif kindId == K.AstDeclaredExternTypeProperty then
		out.isMethod, out.access = node.isMethod == true, ACCESS_NAMES[node.access] or "readwrite"
	elseif kindId == K.AstClassProperty or kindId == K.AstClassMethod then
		out.qualifierStart, out.qualifierFinish = node.qualifierStart, node.qualifierFinish
		out.typeColonStart, out.typeColonFinish = node.typeColonStart, node.typeColonFinish
		out.functionKeywordStart, out.functionKeywordFinish = node.functionKeywordStart, node.functionKeywordFinish
	elseif kindId == K.AstAttr then
		out.attrType = node.type
	end
end
function visitNode(ctx: any, id: number): any
	if id == 0 then
		return nil
	end
	local cached = ctx.memo[id]
	if cached then
		return cached
	end
	local node = ctx.nodes[id]
	local kindId = node.kind
	local out: AstTable = { type = kindNames[kindId], start = node.start, finish = node.finish }
	ctx.memo[id] = out
	local descriptors: { any }? = Schema[kindId]
	if descriptors then
		for _, d in descriptors do
			local key, cat, output = d[1], d[2], d[3] or d[1]
			local value = node[key]
			if cat == "n" or cat == "b" or cat == "local" then
				if value and value ~= 0 then
					out[output] = if cat == "n" then visitNode(ctx, value) else materializeBinding(ctx, value)
				end
			elseif cat == "s" then
				if value and value ~= 0 then
					out[output] = ctx.symbols[value]
				elseif kindId == K.AstExprFunction and key == "debugname" then
					out[output] = ""
				end
			elseif cat == "l" or cat == "B" then
				out[output] = if cat == "l"
					then mapList(ctx, value or 0, visitNode, false)
					else mapList(ctx, value, materializeBinding)
			elseif cat == "r" then
				out[output] = ctx.arena:listItems(value or 0)
			elseif cat == "p" then
				if value then
					out[output] = { start = value.start, finish = value.finish }
				end
			elseif cat == "typelist" then
				local tl: AstTable = { type = "AstTypeList", types = mapList(ctx, value or 0, visitNode, false) }
				local tail = if d[4] then node[d[4]] else nil
				if tail and tail ~= 0 then
					tl.tailType = visitNode(ctx, tail)
				end
				out[output] = tl
			elseif cat == "items" then
				local n = if value and value ~= 0 then ctx.listCounts[value] else 0
				local list: { AstTable } = table.create(n) :: { AstTable }
				for i = 1, n do
					local item = ctx.listValues[ctx.listFirsts[value] + i - 1]
					local data: AstTable = {
						type = "AstExprTableItem",
						kind = ITEM_KINDS[item.kind] or string.lower(item.kind),
						value = visitNode(ctx, item.value),
					}
					if item.key and item.key ~= 0 then
						data.key = visitNode(ctx, item.key)
					end
					list[i] = data
				end
				out[output] = list
			elseif value ~= nil then
				out[output] = value
			end
		end
	end
	finalizeNode(node, kindId, out)
	return out
end
local Ast = {}
--[[ Materializes an arena-backed `ParseResult` into nested `AstTable` records with zero-based half-open byte spans, or `nil` when `result.root == 0`. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/parsing) ]]
function Ast.toTables(result: Types.ParseResult): AstTable?
	local raw: any = result
	if type(raw) ~= "table" or type(raw.arena) ~= "table" or type(raw.root) ~= "number" then
		CallerError.throw("Ast.toTables expected a ParseResult", 2)
	elseif result.root == 0 then
		return nil
	end
	local arena = result.arena
	return visitNode({
		arena = arena,
		nodes = arena.nodes,
		listFirsts = arena.listFirsts,
		listCounts = arena.listCounts,
		listValues = arena.listValues,
		symbols = arena.symbols,
		arenaBindings = arena.bindings,
		memo = table.create(#arena.nodes),
		bindings = table.create(#arena.bindings),
	}, result.root)
end
--[[ Prints an `AstTable` node or `ParseResult` back into valid Luau source code. Throws a caller-framed error on invalid inputs, unknown options, `Ast*Error` nodes, or cyclic trees. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/parsing#printing-ast) ]]
function Ast.print(input: AstTable | Types.ParseResult, options: PrintOptions?): string
	local raw: any = input
	local node: AstTable
	if type(raw) == "table" and type(raw.arena) == "table" and type(raw.root) == "number" then
		if raw.root == 0 then
			CallerError.throw("Ast.print cannot print an empty ParseResult (root == 0)", 2)
		end
		node = Ast.toTables(input :: Types.ParseResult) :: AstTable
	elseif type(raw) == "table" and type(raw.type) == "string" then
		node = input :: AstTable
	else
		CallerError.throw("Ast.print expected an AstTable or ParseResult", 2)
	end
	if cachedPrinter == nil then
		cachedPrinter = require("./Internal/AstPrinter")
	end
	return (cachedPrinter :: AstPrinterModule).printNode(node, options)
end
return table.freeze(Ast)
