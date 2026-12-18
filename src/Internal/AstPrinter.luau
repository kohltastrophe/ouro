--!strict
--!optimize 2
-- Semantic Luau 0.750 AST printer (`Ouro.Ast.print`).
local CallerError = require("./CallerError")
local Suggest = require("./Suggest")
local Types = require("../Types")

CallerError.registerSource()

--- @ignore
type AstTable = Types.AstTable
--- @ignore
type PrintOptions = Types.PrintOptions
--- @ignore
type Context = {
	out: { string },
	n: number,
	lastByte: number,
	indent: string,
	newline: string,
	compact: boolean,
	level: number,
	indents: { [number]: string },
	visiting: { [any]: boolean },
	depth: number,
}

local MAX_DEPTH = 1000

local KEYWORDS: { [string]: boolean } = {
	["and"] = true,
	["break"] = true,
	["do"] = true,
	["else"] = true,
	["elseif"] = true,
	["end"] = true,
	["false"] = true,
	["for"] = true,
	["function"] = true,
	["if"] = true,
	["in"] = true,
	["local"] = true,
	["nil"] = true,
	["not"] = true,
	["or"] = true,
	["repeat"] = true,
	["return"] = true,
	["then"] = true,
	["true"] = true,
	["until"] = true,
	["while"] = true,
}

local BINARY_INFO: { [string]: { sym: string, lp: number, rp: number, rightAssoc: boolean } } = {
	Or = { sym = "or", lp = 1, rp = 1, rightAssoc = false },
	And = { sym = "and", lp = 2, rp = 2, rightAssoc = false },
	CompareLt = { sym = "<", lp = 3, rp = 3, rightAssoc = false },
	CompareLe = { sym = "<=", lp = 3, rp = 3, rightAssoc = false },
	CompareGt = { sym = ">", lp = 3, rp = 3, rightAssoc = false },
	CompareGe = { sym = ">=", lp = 3, rp = 3, rightAssoc = false },
	CompareEq = { sym = "==", lp = 3, rp = 3, rightAssoc = false },
	CompareNe = { sym = "~=", lp = 3, rp = 3, rightAssoc = false },
	Concat = { sym = "..", lp = 5, rp = 4, rightAssoc = true },
	Add = { sym = "+", lp = 6, rp = 6, rightAssoc = false },
	Sub = { sym = "-", lp = 6, rp = 6, rightAssoc = false },
	Mul = { sym = "*", lp = 7, rp = 7, rightAssoc = false },
	Div = { sym = "/", lp = 7, rp = 7, rightAssoc = false },
	FloorDiv = { sym = "//", lp = 7, rp = 7, rightAssoc = false },
	Mod = { sym = "%", lp = 7, rp = 7, rightAssoc = false },
	Pow = { sym = "^", lp = 10, rp = 9, rightAssoc = true },
}

local UNARY_OPS: { [string]: string } = {
	Not = "not",
	Minus = "-",
	Len = "#",
}

local COMPOUND_OPS: { [string]: string } = {
	Add = "+=",
	Sub = "-=",
	Mul = "*=",
	Div = "/=",
	FloorDiv = "//=",
	Mod = "%=",
	Pow = "^=",
	Concat = "..=",
}

local ESCAPES: { [number]: string } = {
	[7] = "\\a",
	[8] = "\\b",
	[9] = "\\t",
	[10] = "\\n",
	[11] = "\\v",
	[12] = "\\f",
	[13] = "\\r",
	[92] = "\\\\",
}

local PREFIX_KINDS: { [string]: boolean } = {
	AstExprLocal = true,
	AstExprGlobal = true,
	AstExprGroup = true,
	AstExprIndexName = true,
	AstExprIndexExpr = true,
	AstExprCall = true,
	AstExprInstantiate = true,
}

local TYPE_PACK_KINDS: { [string]: boolean } = {
	AstTypePackExplicit = true,
	AstTypePackVariadic = true,
	AstTypePackGeneric = true,
}

local ALLOWED_OPTIONS: { [string]: string } = {
	indent = "string",
	newline = "string",
	compact = "boolean",
}

local function fail(msg: string): never
	return CallerError.throw(msg, 2)
end

local function isWordByte(b: number): boolean
	return (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95
end

local function isDigitByte(b: number): boolean
	return b >= 48 and b <= 57
end

local function isValidIdent(name: any): boolean
	if type(name) ~= "string" or #name == 0 or KEYWORDS[name] then
		return false
	end
	local b0 = string.byte(name, 1)
	if not ((b0 >= 65 and b0 <= 90) or (b0 >= 97 and b0 <= 122) or b0 == 95) then
		return false
	end
	for i = 2, #name do
		if not isWordByte(string.byte(name, i)) then
			return false
		end
	end
	return true
end

local function assertIdent(name: any, context: string): string
	if not isValidIdent(name) then
		fail(`Ast.print invalid identifier for {context}: {tostring(name)}`)
	end
	return name :: string
end

local function assertNode(node: any, context: string): AstTable
	if type(node) ~= "table" or type(node.type) ~= "string" then
		fail(`Ast.print expected AST node for {context}`)
	end
	return node :: AstTable
end

local function optList(value: any, context: string): { any }
	if value == nil then
		return {}
	end
	if type(value) ~= "table" then
		fail(`Ast.print expected list table for {context}`)
	end
	return value :: { any }
end

local function needsSpace(last: number, first: number): boolean
	if last == 0 or first == 0 then
		return false
	end
	if isWordByte(last) and isWordByte(first) then
		return true
	end
	if last == 45 and (first == 45 or first == 61 or first == 62) then
		return true
	end
	if last == 46 and (first == 46 or isDigitByte(first)) then
		return true
	end
	if isDigitByte(last) and first == 46 then
		return true
	end
	if
		first == 61
		and (
			last == 60
			or last == 62
			or last == 61
			or last == 126
			or last == 43
			or last == 42
			or last == 47
			or last == 37
			or last == 94
		)
	then
		return true
	end
	if last == 47 and first == 47 then
		return true
	end
	if last == 58 and first == 58 then
		return true
	end
	if last == 91 and (first == 91 or first == 61) then
		return true
	end
	if last == 123 and first == 123 then
		return true
	end
	return false
end

local function push(ctx: Context, text: string)
	if #text == 0 then
		return
	end
	local n = ctx.n + 1
	ctx.n = n
	ctx.out[n] = text
	ctx.lastByte = string.byte(text, #text)
end

local function tok(ctx: Context, text: string)
	if #text == 0 then
		return
	end
	if needsSpace(ctx.lastByte, string.byte(text, 1)) then
		push(ctx, " ")
	end
	push(ctx, text)
end

local function sp(ctx: Context)
	if not ctx.compact and ctx.lastByte ~= 32 and ctx.lastByte ~= 10 and ctx.lastByte ~= 9 and ctx.lastByte ~= 0 then
		push(ctx, " ")
	end
end

local function nl(ctx: Context)
	if ctx.compact then
		return
	end
	local ind = ctx.indents[ctx.level]
	if ind == nil then
		ind = string.rep(ctx.indent, ctx.level)
		ctx.indents[ctx.level] = ind
	end
	push(ctx, ctx.newline)
	if #ind > 0 then
		push(ctx, ind)
	end
end

local function enterNode(ctx: Context, node: any)
	if ctx.visiting[node] then
		fail("Ast.print encountered a cyclic AST node")
	end
	local d = ctx.depth + 1
	if d > MAX_DEPTH then
		fail("Ast.print exceeded maximum AST nesting depth")
	end
	ctx.visiting[node] = true
	ctx.depth = d
end

local function leaveNode(ctx: Context, node: any)
	ctx.visiting[node] = nil
	ctx.depth -= 1
end

local function escapeStringBody(str: string, delim: number, escapeBrace: boolean): string
	local len = #str
	local parts: { string } = {}
	local pCount = 0
	local runStart = 1
	for i = 1, len do
		local b = string.byte(str, i)
		local esc: string? = nil
		if b == delim then
			esc = "\\" .. string.char(delim)
		elseif escapeBrace and b == 123 then
			esc = "\\{"
		elseif ESCAPES[b] ~= nil then
			esc = ESCAPES[b]
		elseif b < 32 or b >= 127 then
			local nextB = if i < len then string.byte(str, i + 1) else 0
			esc = if isDigitByte(nextB) then string.format("\\%03d", b) else string.format("\\%d", b)
		end
		if esc ~= nil then
			if i > runStart then
				pCount += 1
				parts[pCount] = string.sub(str, runStart, i - 1)
			end
			pCount += 1
			parts[pCount] = esc
			runStart = i + 1
		end
	end
	if pCount == 0 then
		return str
	end
	if runStart <= len then
		pCount += 1
		parts[pCount] = string.sub(str, runStart, len)
	end
	return table.concat(parts)
end

local function quoteString(str: string): string
	return '"' .. escapeStringBody(str, 34, false) .. '"'
end

local function formatPositiveFinite(v: number): string
	if v == 0 then
		return "0"
	end
	if v == math.floor(v) and v <= 9007199254740992 then
		return string.format("%.0f", v)
	end
	local s = tostring(v)
	if tonumber(s) == v and string.find(s, "^[0-9]") ~= nil then
		return s
	end
	return string.format("%.17g", v)
end

local function exprEndsBlock(node: AstTable): boolean
	local t = node.type
	if
		t == "AstStatExpr"
		or t == "AstStatAssign"
		or t == "AstStatCompoundAssign"
		or t == "AstStatRepeat"
		or t == "AstStatReturn"
	then
		return true
	end
	if t == "AstStatLocal" then
		return type(node.values) == "table" and #(node.values :: { any }) > 0
	end
	return false
end

local printExpr: (ctx: Context, node: any, minPrec: number, noTrailingIf: boolean?, noTrailingLt: boolean?) -> ()
local printStat: (ctx: Context, node: any, isTopBlock: boolean) -> ()
local printBlockBody: (ctx: Context, block: any, indentBody: boolean) -> ()
local printType: (ctx: Context, node: any, wrapInCompound: boolean, hasFollowing: boolean?) -> ()
local printTypePack: (ctx: Context, node: any, requireParensSingle: boolean) -> ()

local function printBinding(ctx: Context, binding: any, context: string)
	if type(binding) ~= "table" or (binding.type ~= nil and binding.type ~= "AstLocal") then
		fail(`Ast.print expected AstLocal binding for {context}`)
	end
	tok(ctx, assertIdent(binding.name, context))
	if binding.luauType ~= nil then
		tok(ctx, ":")
		sp(ctx)
		printType(ctx, binding.luauType, false)
	end
end

local function printConditionLocal(ctx: Context, condLocal: any, context: string)
	if type(condLocal) ~= "table" or (condLocal.type ~= nil and condLocal.type ~= "AstLocal") then
		fail(`Ast.print expected AstLocal for {context}`)
	end
	tok(ctx, if condLocal.isConst == true then "const" else "local")
	sp(ctx)
	printBinding(ctx, condLocal, context)
	sp(ctx)
	tok(ctx, "=")
	sp(ctx)
end

local function printAttr(ctx: Context, attr: any)
	local node = assertNode(attr, "attribute")
	if node.type ~= "AstAttr" then
		fail(`Ast.print expected AstAttr, got {node.type}`)
	end
	enterNode(ctx, node)
	local name = assertIdent(node.name, "AstAttr.name")
	local args = optList(node.args, "AstAttr.args")
	if #args == 0 then
		tok(ctx, "@" .. name)
	else
		tok(ctx, "@[")
		tok(ctx, name)
		tok(ctx, "(")
		for i = 1, #args do
			if i > 1 then
				tok(ctx, ",")
				sp(ctx)
			end
			printExpr(ctx, args[i], 0)
		end
		tok(ctx, ")]")
	end
	leaveNode(ctx, node)
end

local function printAttributes(ctx: Context, attrs: any, multiline: boolean)
	local list = optList(attrs, "attributes")
	for i = 1, #list do
		printAttr(ctx, list[i])
		if multiline and not ctx.compact then
			nl(ctx)
		else
			sp(ctx)
		end
	end
end

local function printGenerics(ctx: Context, generics: any, genericPacks: any)
	local gs = optList(generics, "generics")
	local gps = optList(genericPacks, "genericPacks")
	if #gs == 0 and #gps == 0 then
		return
	end
	tok(ctx, "<")
	local first = true
	for i = 1, #gs do
		if not first then
			tok(ctx, ",")
			sp(ctx)
		end
		first = false
		local g = assertNode(gs[i], "generic type")
		if g.type ~= "AstGenericType" then
			fail(`Ast.print expected AstGenericType, got {g.type}`)
		end
		enterNode(ctx, g)
		tok(ctx, assertIdent(g.name, "AstGenericType.name"))
		if g.luauType ~= nil then
			sp(ctx)
			tok(ctx, "=")
			sp(ctx)
			printType(ctx, g.luauType, false)
		end
		leaveNode(ctx, g)
	end
	for i = 1, #gps do
		if not first then
			tok(ctx, ",")
			sp(ctx)
		end
		first = false
		local gp = assertNode(gps[i], "generic type pack")
		if gp.type ~= "AstGenericTypePack" then
			fail(`Ast.print expected AstGenericTypePack, got {gp.type}`)
		end
		enterNode(ctx, gp)
		tok(ctx, assertIdent(gp.name, "AstGenericTypePack.name"))
		tok(ctx, "...")
		if gp.luauType ~= nil then
			sp(ctx)
			tok(ctx, "=")
			sp(ctx)
			printTypePack(ctx, gp.luauType, true)
		end
		leaveNode(ctx, gp)
	end
	tok(ctx, ">")
end

local function printVarargAnnotation(ctx: Context, ann: any)
	local node = assertNode(ann, "varargAnnotation")
	if node.type == "AstTypePackVariadic" then
		enterNode(ctx, node)
		printType(ctx, node.variadicType, false)
		leaveNode(ctx, node)
	elseif node.type == "AstTypePackGeneric" then
		printTypePack(ctx, node, false)
	else
		printType(ctx, node, false)
	end
end

local function printFunctionBody(ctx: Context, fn: AstTable)
	printGenerics(ctx, fn.generics, fn.genericPacks)
	tok(ctx, "(")
	local args = optList(fn.args, "AstExprFunction.args")
	for i = 1, #args do
		if i > 1 then
			tok(ctx, ",")
			sp(ctx)
		end
		printBinding(ctx, args[i], "AstExprFunction.args")
	end
	if fn.vararg == true then
		if #args > 0 then
			tok(ctx, ",")
			sp(ctx)
		end
		tok(ctx, "...")
		if fn.varargAnnotation ~= nil then
			tok(ctx, ":")
			sp(ctx)
			printVarargAnnotation(ctx, fn.varargAnnotation)
		end
	end
	tok(ctx, ")")
	if fn.returnAnnotation ~= nil then
		tok(ctx, ":")
		sp(ctx)
		printTypePack(ctx, fn.returnAnnotation, false)
	end
	printBlockBody(ctx, fn.body, true)
	tok(ctx, "end")
end

local function printFuncName(ctx: Context, node: any)
	local n = assertNode(node, "AstStatFunction.name")
	enterNode(ctx, n)
	if n.type == "AstExprGlobal" then
		tok(ctx, assertIdent(n.global, "AstExprGlobal.global"))
	elseif n.type == "AstExprLocal" then
		local loc = n["local"]
		if type(loc) ~= "table" then
			fail("Ast.print expected AstLocal table on AstExprLocal.local")
		end
		tok(ctx, assertIdent(loc.name, "AstExprLocal.local.name"))
	elseif n.type == "AstExprIndexName" then
		printFuncName(ctx, n.expr)
		local op: any = if n.op == nil then "." else n.op
		if op ~= "." and op ~= ":" then
			fail(`Ast.print invalid AstExprIndexName.op: {tostring(op)}`)
		end
		tok(ctx, op :: string)
		tok(ctx, assertIdent(n.index, "AstStatFunction.name"))
	else
		fail(`Ast.print invalid AstStatFunction.name node: {n.type}`)
	end
	leaveNode(ctx, n)
end

local function printAccessPrefix(ctx: Context, access: any)
	if access == nil or access == "readwrite" then
		return
	end
	if access == "read" or access == "write" then
		tok(ctx, access)
		sp(ctx)
	else
		fail(`Ast.print invalid access modifier: {tostring(access)}`)
	end
end

local function printTableProp(ctx: Context, node: AstTable)
	enterNode(ctx, node)
	printAccessPrefix(ctx, node.access)
	local name = node.name
	if type(name) ~= "string" then
		fail("Ast.print expected string for AstTableProp.name")
	end
	if isValidIdent(name) then
		tok(ctx, name)
	else
		tok(ctx, "[")
		tok(ctx, quoteString(name))
		tok(ctx, "]")
	end
	tok(ctx, ":")
	sp(ctx)
	printType(ctx, node.propType, false)
	leaveNode(ctx, node)
end

local function printTableIndexer(ctx: Context, node: AstTable)
	enterNode(ctx, node)
	printAccessPrefix(ctx, node.access)
	tok(ctx, "[")
	printType(ctx, node.indexType, false)
	tok(ctx, "]:")
	sp(ctx)
	printType(ctx, node.resultType, false)
	leaveNode(ctx, node)
end

local function printTypeListArgs(
	ctx: Context,
	typeList: any,
	argNames: any,
	asDeclParams: boolean,
	leadingSelf: boolean
)
	local tl = assertNode(typeList, "AstTypeList")
	if tl.type ~= "AstTypeList" then
		fail(`Ast.print expected AstTypeList, got {tl.type}`)
	end
	enterNode(ctx, tl)
	local types = optList(tl.types, "AstTypeList.types")
	local names = optList(argNames, "argNames")
	local count = 0
	if leadingSelf then
		tok(ctx, "self")
		count = 1
	end
	for i = 1, #types do
		if count > 0 then
			tok(ctx, ",")
			sp(ctx)
		end
		count += 1
		local argName = names[i]
		if argName ~= nil and argName ~= false then
			local an = assertNode(argName, "AstArgumentName")
			if an.type ~= "AstArgumentName" then
				fail(`Ast.print expected AstArgumentName, got {an.type}`)
			end
			tok(ctx, assertIdent(an.name, "AstArgumentName.name"))
			tok(ctx, ":")
			sp(ctx)
		end
		printType(ctx, types[i], false)
	end
	if tl.tailType ~= nil then
		if count > 0 then
			tok(ctx, ",")
			sp(ctx)
		end
		if asDeclParams then
			tok(ctx, "...")
			tok(ctx, ":")
			sp(ctx)
			printVarargAnnotation(ctx, tl.tailType)
		else
			printTypePack(ctx, tl.tailType, false)
		end
	end
	leaveNode(ctx, tl)
end

printTypePack = function(ctx: Context, raw: any, requireParensSingle: boolean)
	local node = assertNode(raw, "type pack")
	local kind = node.type
	if kind == "AstTypePackVariadic" then
		enterNode(ctx, node)
		tok(ctx, "...")
		printType(ctx, node.variadicType, false)
		leaveNode(ctx, node)
	elseif kind == "AstTypePackGeneric" then
		enterNode(ctx, node)
		tok(ctx, assertIdent(node.genericName, "AstTypePackGeneric.genericName"))
		tok(ctx, "...")
		leaveNode(ctx, node)
	elseif kind == "AstTypePackExplicit" then
		enterNode(ctx, node)
		local tl = assertNode(node.typeList, "AstTypePackExplicit.typeList")
		if tl.type ~= "AstTypeList" then
			fail(`Ast.print expected AstTypeList for AstTypePackExplicit.typeList, got {tl.type}`)
		end
		enterNode(ctx, tl)
		local types = optList(tl.types, "AstTypeList.types")
		local tail = tl.tailType
		if #types == 1 and tail == nil and not requireParensSingle then
			local single = assertNode(types[1], "AstTypePackExplicit element")
			if TYPE_PACK_KINDS[single.type] then
				tok(ctx, "(")
				printTypePack(ctx, single, true)
				tok(ctx, ")")
			else
				printType(ctx, single, false)
			end
		else
			tok(ctx, "(")
			for i = 1, #types do
				if i > 1 then
					tok(ctx, ",")
					sp(ctx)
				end
				printType(ctx, types[i], false)
			end
			if tail ~= nil then
				if #types > 0 then
					tok(ctx, ",")
					sp(ctx)
				end
				printTypePack(ctx, tail, true)
			end
			tok(ctx, ")")
		end
		leaveNode(ctx, tl)
		leaveNode(ctx, node)
	else
		printType(ctx, node, false)
	end
end

local function fnTypeNeedsParens(fn: AstTable, hasFollowing: boolean): boolean
	if not hasFollowing then
		return false
	end
	local ret = fn.returnTypes
	if type(ret) == "table" then
		if ret.type == "AstTypePackGeneric" then
			return false
		end
		if ret.type == "AstTypePackExplicit" and type(ret.typeList) == "table" then
			local types = ret.typeList.types
			local count = if type(types) == "table" then #types else 0
			if count ~= 1 or ret.typeList.tailType ~= nil then
				return false
			end
		end
	end
	return true
end

local function printTypeArgs(ctx: Context, list: { any }, openTok: string, closeTok: string, label: string)
	tok(ctx, openTok)
	for i = 1, #list do
		if i > 1 then
			tok(ctx, ",")
			sp(ctx)
		end
		local item = assertNode(list[i], label)
		if TYPE_PACK_KINDS[item.type] then
			printTypePack(ctx, item, true)
		else
			printType(ctx, item, false)
		end
	end
	tok(ctx, closeTok)
end

printType = function(ctx: Context, raw: any, wrapInCompound: boolean, hasFollowing: boolean?)
	local node = assertNode(raw, "type")
	local kind = node.type
	if kind == "AstTypeError" then
		fail("Ast.print cannot print AstTypeError nodes")
	end
	enterNode(ctx, node)
	if kind == "AstTypeReference" then
		local prefix = node.prefix
		local name = node.name
		local params = optList(node.parameters, "AstTypeReference.parameters")
		local hasParams = node.hasParameterList == true or #params > 0
		if prefix ~= nil then
			tok(ctx, assertIdent(prefix, "AstTypeReference.prefix"))
			tok(ctx, ".")
			tok(ctx, assertIdent(name, "AstTypeReference.name"))
		elseif name == "nil" and not hasParams then
			tok(ctx, "nil")
		else
			tok(ctx, assertIdent(name, "AstTypeReference.name"))
		end
		if hasParams then
			printTypeArgs(ctx, params, "<", ">", "AstTypeReference parameter")
		end
	elseif kind == "AstTypeSingletonBool" then
		if type(node.value) ~= "boolean" then
			fail("Ast.print expected boolean for AstTypeSingletonBool.value")
		end
		tok(ctx, if node.value then "true" else "false")
	elseif kind == "AstTypeSingletonString" then
		if type(node.value) ~= "string" then
			fail("Ast.print expected string for AstTypeSingletonString.value")
		end
		tok(ctx, quoteString(node.value))
	elseif kind == "AstTypeTypeof" then
		tok(ctx, "typeof(")
		printExpr(ctx, node.expr, 0)
		tok(ctx, ")")
	elseif kind == "AstTypeGroup" then
		tok(ctx, "(")
		printType(ctx, node.inner, false)
		tok(ctx, ")")
	elseif kind == "AstTypeOptional" then
		tok(ctx, "?")
	elseif kind == "AstTypeTable" then
		local props = optList(node.props, "AstTypeTable.props")
		local indexer = node.indexer
		if #props == 0 and indexer == nil then
			tok(ctx, "{}")
		else
			tok(ctx, "{")
			sp(ctx)
			local count = 0
			for i = 1, #props do
				if count > 0 then
					tok(ctx, ",")
					sp(ctx)
				end
				count += 1
				local prop = assertNode(props[i], "AstTableProp")
				if prop.type ~= "AstTableProp" then
					fail(`Ast.print expected AstTableProp, got {prop.type}`)
				end
				printTableProp(ctx, prop)
			end
			if indexer ~= nil then
				if count > 0 then
					tok(ctx, ",")
					sp(ctx)
				end
				local idx = assertNode(indexer, "AstTableIndexer")
				if idx.type ~= "AstTableIndexer" then
					fail(`Ast.print expected AstTableIndexer, got {idx.type}`)
				end
				printTableIndexer(ctx, idx)
			end
			sp(ctx)
			tok(ctx, "}")
		end
	elseif kind == "AstTypeFunction" then
		local parens = wrapInCompound and fnTypeNeedsParens(node, hasFollowing == true)
		if parens then
			tok(ctx, "(")
		end
		printAttributes(ctx, node.attributes, false)
		printGenerics(ctx, node.generics, node.genericPacks)
		tok(ctx, "(")
		printTypeListArgs(ctx, node.argTypes, node.argNames, false, false)
		tok(ctx, ")")
		sp(ctx)
		tok(ctx, "->")
		sp(ctx)
		printTypePack(ctx, node.returnTypes, false)
		if parens then
			tok(ctx, ")")
		end
	elseif kind == "AstTypeUnion" then
		local types = optList(node.types, "AstTypeUnion.types")
		if #types == 0 then
			fail("Ast.print AstTypeUnion requires at least one type")
		end
		if wrapInCompound then
			tok(ctx, "(")
		end
		if #types == 1 then
			local only = assertNode(types[1], "AstTypeUnion element")
			if only.type == "AstTypeOptional" then
				fail("Ast.print AstTypeUnion cannot start with AstTypeOptional")
			end
			tok(ctx, "|")
			sp(ctx)
			printType(ctx, only, true, false)
		else
			for i = 1, #types do
				local item = assertNode(types[i], "AstTypeUnion element")
				if item.type == "AstTypeOptional" then
					if i == 1 then
						fail("Ast.print AstTypeUnion cannot start with AstTypeOptional")
					end
					tok(ctx, "?")
				else
					if i > 1 then
						sp(ctx)
						tok(ctx, "|")
						sp(ctx)
					end
					printType(ctx, item, true, i < #types)
				end
			end
		end
		if wrapInCompound then
			tok(ctx, ")")
		end
	elseif kind == "AstTypeIntersection" then
		local types = optList(node.types, "AstTypeIntersection.types")
		if #types == 0 then
			fail("Ast.print AstTypeIntersection requires at least one type")
		end
		if wrapInCompound then
			tok(ctx, "(")
		end
		if #types == 1 then
			tok(ctx, "&")
			sp(ctx)
			printType(ctx, types[1], true, false)
		else
			for i = 1, #types do
				if i > 1 then
					sp(ctx)
					tok(ctx, "&")
					sp(ctx)
				end
				printType(ctx, types[i], true, i < #types)
			end
		end
		if wrapInCompound then
			tok(ctx, ")")
		end
	else
		fail(`Ast.print unknown type node: {kind}`)
	end
	leaveNode(ctx, node)
end

local function printPrefixExpr(ctx: Context, raw: any)
	local node = assertNode(raw, "prefix expression")
	if PREFIX_KINDS[node.type] then
		printExpr(ctx, node, 12)
	else
		tok(ctx, "(")
		printExpr(ctx, node, 0)
		tok(ctx, ")")
	end
end

printExpr = function(ctx: Context, raw: any, minPrec: number, noTrailingIf: boolean?, noTrailingLt: boolean?)
	local node = assertNode(raw, "expression")
	local kind = node.type
	if kind == "AstExprError" then
		fail("Ast.print cannot print AstExprError nodes")
	end
	enterNode(ctx, node)
	if kind == "AstExprGroup" then
		tok(ctx, "(")
		printExpr(ctx, node.expr, 0)
		tok(ctx, ")")
	elseif kind == "AstExprConstantNil" then
		tok(ctx, "nil")
	elseif kind == "AstExprConstantBool" then
		if type(node.value) ~= "boolean" then
			fail("Ast.print expected boolean for AstExprConstantBool.value")
		end
		tok(ctx, if node.value then "true" else "false")
	elseif kind == "AstExprConstantNumber" then
		local v = node.value
		if type(v) ~= "number" then
			fail("Ast.print expected number for AstExprConstantNumber.value")
		end
		if v ~= v then
			local parens = minPrec > 7
			if parens then
				tok(ctx, "(")
			end
			tok(ctx, "0")
			sp(ctx)
			tok(ctx, "/")
			sp(ctx)
			tok(ctx, "0")
			if parens then
				tok(ctx, ")")
			end
		elseif v == math.huge then
			local parens = minPrec > 7
			if parens then
				tok(ctx, "(")
			end
			tok(ctx, "1")
			sp(ctx)
			tok(ctx, "/")
			sp(ctx)
			tok(ctx, "0")
			if parens then
				tok(ctx, ")")
			end
		elseif v == -math.huge then
			local parens = minPrec > 7
			if parens then
				tok(ctx, "(")
			end
			tok(ctx, "-1")
			sp(ctx)
			tok(ctx, "/")
			sp(ctx)
			tok(ctx, "0")
			if parens then
				tok(ctx, ")")
			end
		elseif v < 0 or (v == 0 and 1 / v < 0) then
			local parens = minPrec > 8
			if parens then
				tok(ctx, "(")
			end
			tok(ctx, "-")
			tok(ctx, formatPositiveFinite(-v))
			if parens then
				tok(ctx, ")")
			end
		else
			tok(ctx, formatPositiveFinite(v))
		end
	elseif kind == "AstExprConstantString" then
		if type(node.value) ~= "string" then
			fail("Ast.print expected string for AstExprConstantString.value")
		end
		tok(ctx, quoteString(node.value))
	elseif kind == "AstExprLocal" then
		local loc = node["local"]
		if type(loc) ~= "table" then
			fail("Ast.print expected AstLocal table on AstExprLocal.local")
		end
		tok(ctx, assertIdent(loc.name, "AstExprLocal.local.name"))
	elseif kind == "AstExprGlobal" then
		tok(ctx, assertIdent(node.global, "AstExprGlobal.global"))
	elseif kind == "AstExprVarargs" then
		tok(ctx, "...")
	elseif kind == "AstExprIndexName" then
		printPrefixExpr(ctx, node.expr)
		local op = if node.op == nil then "." else node.op
		local index = node.index
		if type(index) ~= "string" then
			fail("Ast.print expected string for AstExprIndexName.index")
		end
		if op == ":" then
			tok(ctx, ":")
			tok(ctx, assertIdent(index, "AstExprIndexName.index"))
		elseif op == "." then
			if node.privateAccess == true then
				tok(ctx, ".")
				tok(ctx, assertIdent(index, "AstExprIndexName.index"))
			elseif isValidIdent(index) then
				tok(ctx, ".")
				tok(ctx, index)
			else
				tok(ctx, "[")
				tok(ctx, quoteString(index))
				tok(ctx, "]")
			end
		else
			fail(`Ast.print invalid AstExprIndexName.op: {tostring(op)}`)
		end
	elseif kind == "AstExprIndexExpr" then
		printPrefixExpr(ctx, node.expr)
		tok(ctx, "[")
		printExpr(ctx, node.index, 0)
		tok(ctx, "]")
	elseif kind == "AstExprInstantiate" then
		printPrefixExpr(ctx, node.expr)
		local targs = optList(node.typeArguments, "AstExprInstantiate.typeArguments")
		if #targs == 0 then
			fail("Ast.print AstExprInstantiate requires at least one typeArgument")
		end
		printTypeArgs(ctx, targs, "<<", ">>", "AstExprInstantiate typeArgument")
	elseif kind == "AstExprCall" then
		local fn = assertNode(node.func, "AstExprCall.func")
		if node.self == true and fn.type == "AstExprIndexName" and fn.op ~= ":" then
			enterNode(ctx, fn)
			printPrefixExpr(ctx, fn.expr)
			tok(ctx, ":")
			tok(ctx, assertIdent(fn.index, "AstExprIndexName.index"))
			leaveNode(ctx, fn)
		else
			printPrefixExpr(ctx, fn)
		end
		local targs = optList(node.typeArguments, "AstExprCall.typeArguments")
		if #targs > 0 then
			printTypeArgs(ctx, targs, "<<", ">>", "AstExprCall typeArgument")
		end
		tok(ctx, "(")
		local args = optList(node.args, "AstExprCall.args")
		for i = 1, #args do
			if i > 1 then
				tok(ctx, ",")
				sp(ctx)
			end
			printExpr(ctx, args[i], 0)
		end
		tok(ctx, ")")
	elseif kind == "AstExprFunction" then
		printAttributes(ctx, node.attributes, false)
		tok(ctx, "function")
		printFunctionBody(ctx, node)
	elseif kind == "AstExprTable" then
		local items = optList(node.items, "AstExprTable.items")
		if #items == 0 then
			tok(ctx, "{}")
		else
			tok(ctx, "{")
			sp(ctx)
			for i = 1, #items do
				if i > 1 then
					tok(ctx, ",")
					sp(ctx)
				end
				local item = items[i]
				if type(item) ~= "table" then
					fail("Ast.print expected AstExprTableItem table")
				end
				local ik = item.kind
				if ik == "item" then
					printExpr(ctx, item.value, 0)
				elseif ik == "record" then
					local keyNode = assertNode(item.key, "AstExprTableItem.key")
					if keyNode.type ~= "AstExprConstantString" or type(keyNode.value) ~= "string" then
						fail("Ast.print expected AstExprConstantString key for record table item")
					end
					if isValidIdent(keyNode.value) then
						tok(ctx, keyNode.value)
					else
						tok(ctx, "[")
						tok(ctx, quoteString(keyNode.value))
						tok(ctx, "]")
					end
					sp(ctx)
					tok(ctx, "=")
					sp(ctx)
					printExpr(ctx, item.value, 0)
				elseif ik == "general" then
					tok(ctx, "[")
					printExpr(ctx, item.key, 0)
					tok(ctx, "]")
					sp(ctx)
					tok(ctx, "=")
					sp(ctx)
					printExpr(ctx, item.value, 0)
				else
					fail(`Ast.print unknown AstExprTableItem.kind: {tostring(ik)}`)
				end
			end
			sp(ctx)
			tok(ctx, "}")
		end
	elseif kind == "AstExprUnary" then
		local op = UNARY_OPS[node.op]
		if op == nil then
			fail(`Ast.print unknown AstExprUnary.op: {tostring(node.op)}`)
		end
		local parens = minPrec > 8
		if parens then
			tok(ctx, "(")
		end
		tok(ctx, op)
		if op == "not" then
			sp(ctx)
		end
		printExpr(ctx, node.expr, 8, if parens then nil else noTrailingIf, if parens then nil else noTrailingLt)
		if parens then
			tok(ctx, ")")
		end
	elseif kind == "AstExprBinary" then
		local info = BINARY_INFO[node.op]
		if info == nil then
			fail(`Ast.print unknown AstExprBinary.op: {tostring(node.op)}`)
		end
		local parens = info.lp < minPrec
		if parens then
			tok(ctx, "(")
		end
		local leftPrec = if info.rightAssoc then info.lp + 1 else info.lp
		local rightPrec = if node.op == "Pow" then 8 elseif info.rightAssoc then info.rp else info.rp + 1
		printExpr(ctx, node.left, leftPrec, true, node.op == "CompareLt")
		sp(ctx)
		tok(ctx, info.sym)
		sp(ctx)
		printExpr(
			ctx,
			node.right,
			rightPrec,
			if parens then nil else noTrailingIf,
			if parens then nil else noTrailingLt
		)
		if parens then
			tok(ctx, ")")
		end
	elseif kind == "AstExprTypeAssertion" then
		local parens = minPrec > 11 or noTrailingLt == true
		if parens then
			tok(ctx, "(")
		end
		printExpr(ctx, node.expr, 12, true)
		sp(ctx)
		tok(ctx, "::")
		sp(ctx)
		printType(ctx, node.annotation, false)
		if parens then
			tok(ctx, ")")
		end
	elseif kind == "AstExprIfElse" then
		local parens = noTrailingIf == true
		if parens then
			tok(ctx, "(")
		end
		local cur: AstTable = node
		local isFirst = true
		local visitedChain: { AstTable } = {}
		while true do
			if not isFirst then
				enterNode(ctx, cur)
				visitedChain[#visitedChain + 1] = cur
			end
			tok(ctx, if isFirst then "if" else "elseif")
			sp(ctx)
			if cur.conditionLocal ~= nil then
				printConditionLocal(ctx, cur.conditionLocal, "AstExprIfElse.conditionLocal")
			end
			printExpr(ctx, cur.condition, 0)
			sp(ctx)
			tok(ctx, "then")
			sp(ctx)
			printExpr(ctx, cur.trueExpr, 0)
			sp(ctx)
			local fe = assertNode(cur.falseExpr, "AstExprIfElse.falseExpr")
			if fe.type == "AstExprIfElse" then
				cur = fe
				isFirst = false
			else
				tok(ctx, "else")
				sp(ctx)
				printExpr(ctx, fe, 0)
				break
			end
		end
		for i = #visitedChain, 1, -1 do
			leaveNode(ctx, visitedChain[i])
		end
		if parens then
			tok(ctx, ")")
		end
	elseif kind == "AstExprInterpString" then
		local strings = optList(node.strings, "AstExprInterpString.strings")
		local exprs = optList(node.expressions, "AstExprInterpString.expressions")
		if #strings ~= #exprs + 1 then
			fail("Ast.print AstExprInterpString requires #strings == #expressions + 1")
		end
		local s1 = strings[1]
		if type(s1) ~= "string" then
			fail("Ast.print expected string in AstExprInterpString.strings")
		end
		tok(ctx, "`")
		push(ctx, escapeStringBody(s1, 96, true))
		for i = 1, #exprs do
			push(ctx, "{")
			printExpr(ctx, exprs[i], 0)
			push(ctx, "}")
			local seg = strings[i + 1]
			if type(seg) ~= "string" then
				fail("Ast.print expected string in AstExprInterpString.strings")
			end
			push(ctx, escapeStringBody(seg, 96, true))
		end
		push(ctx, "`")
	else
		fail(`Ast.print unknown expression node: {kind}`)
	end
	leaveNode(ctx, node)
end

printBlockBody = function(ctx: Context, raw: any, indentBody: boolean)
	local block = assertNode(raw, "AstStatBlock")
	if block.type ~= "AstStatBlock" then
		fail(`Ast.print expected AstStatBlock, got {block.type}`)
	end
	enterNode(ctx, block)
	local body = optList(block.body, "AstStatBlock.body")
	if indentBody then
		ctx.level += 1
	end
	local prevEndsExpr = false
	for i = 1, #body do
		local stmt = assertNode(body[i], "statement")
		local prevN = ctx.n
		if i > 1 or indentBody then
			nl(ctx)
		end
		local stmtStartN = ctx.n + 1
		printStat(ctx, stmt, false)
		if prevEndsExpr and stmtStartN <= ctx.n and string.byte(ctx.out[stmtStartN], 1) == 40 then
			if ctx.compact then
				table.insert(ctx.out, stmtStartN, ";")
				ctx.n += 1
			else
				table.insert(ctx.out, prevN + 1, ";")
				ctx.n += 1
			end
		end
		prevEndsExpr = exprEndsBlock(stmt)
	end
	if indentBody then
		ctx.level -= 1
		if #body > 0 then
			nl(ctx)
		else
			sp(ctx)
		end
	end
	leaveNode(ctx, block)
end

local function printDeclaredExternProp(ctx: Context, raw: any)
	local prop = assertNode(raw, "AstDeclaredExternTypeProperty")
	if prop.type ~= "AstDeclaredExternTypeProperty" then
		fail(`Ast.print expected AstDeclaredExternTypeProperty, got {prop.type}`)
	end
	enterNode(ctx, prop)
	local name = prop.name
	if type(name) ~= "string" then
		fail("Ast.print expected string for AstDeclaredExternTypeProperty.name")
	end
	if prop.isMethod == true then
		local fnType = assertNode(prop.luauType, "AstDeclaredExternTypeProperty method type")
		if fnType.type ~= "AstTypeFunction" then
			fail(`Ast.print expected AstTypeFunction for extern type method, got {fnType.type}`)
		end
		enterNode(ctx, fnType)
		printAttributes(ctx, fnType.attributes, true)
		tok(ctx, "function")
		sp(ctx)
		tok(ctx, assertIdent(name, "AstDeclaredExternTypeProperty.name"))
		tok(ctx, "(")
		printTypeListArgs(ctx, fnType.argTypes, fnType.argNames, true, true)
		tok(ctx, "):")
		sp(ctx)
		printTypePack(ctx, fnType.returnTypes, false)
		leaveNode(ctx, fnType)
	else
		if isValidIdent(name) then
			printAccessPrefix(ctx, prop.access)
			tok(ctx, name)
		else
			if prop.access ~= nil and prop.access ~= "readwrite" then
				fail("Ast.print bracketed extern type property cannot have read/write access")
			end
			tok(ctx, "[")
			tok(ctx, quoteString(name))
			tok(ctx, "]")
		end
		tok(ctx, ":")
		sp(ctx)
		printType(ctx, prop.luauType, false)
	end
	leaveNode(ctx, prop)
end

local function printClassMember(ctx: Context, raw: any)
	local member = assertNode(raw, "class member")
	local kind = member.type
	enterNode(ctx, member)
	if kind == "AstClassProperty" then
		local acc = member.access
		if acc == "Public" then
			tok(ctx, "public")
			sp(ctx)
		elseif acc == "Private" then
			tok(ctx, "private")
			sp(ctx)
		else
			fail(`Ast.print invalid AstClassProperty.access: {tostring(acc)}`)
		end
		tok(ctx, assertIdent(member.name, "AstClassProperty.name"))
		if member.luauType ~= nil then
			tok(ctx, ":")
			sp(ctx)
			printType(ctx, member.luauType, false)
		end
	elseif kind == "AstClassMethod" then
		local acc = member.access
		if acc == "Private" then
			tok(ctx, "private")
			sp(ctx)
		elseif acc == "Public" then
			tok(ctx, "public")
			sp(ctx)
		elseif acc ~= nil then
			fail(`Ast.print invalid AstClassMethod.access: {tostring(acc)}`)
		end
		tok(ctx, "function")
		sp(ctx)
		tok(ctx, assertIdent(member.functionName, "AstClassMethod.functionName"))
		local fn = assertNode(member["function"], "AstClassMethod.function")
		if fn.type ~= "AstExprFunction" then
			fail(`Ast.print expected AstExprFunction for AstClassMethod.function, got {fn.type}`)
		end
		enterNode(ctx, fn)
		printFunctionBody(ctx, fn)
		leaveNode(ctx, fn)
	else
		fail(`Ast.print unknown class member node: {kind}`)
	end
	leaveNode(ctx, member)
end

printStat = function(ctx: Context, raw: any, isTopBlock: boolean)
	local node = assertNode(raw, "statement")
	local kind = node.type
	if kind == "AstStatError" then
		fail("Ast.print cannot print AstStatError nodes")
	end
	if kind == "AstStatBlock" then
		if isTopBlock then
			printBlockBody(ctx, node, false)
		else
			tok(ctx, "do")
			printBlockBody(ctx, node, true)
			tok(ctx, "end")
		end
		return
	end
	enterNode(ctx, node)
	if kind == "AstStatIf" then
		local cur: AstTable = node
		local isFirst = true
		local visitedChain: { AstTable } = {}
		while true do
			if not isFirst then
				enterNode(ctx, cur)
				visitedChain[#visitedChain + 1] = cur
			end
			tok(ctx, if isFirst then "if" else "elseif")
			sp(ctx)
			if cur.conditionLocal ~= nil then
				printConditionLocal(ctx, cur.conditionLocal, "AstStatIf.conditionLocal")
			end
			printExpr(ctx, cur.condition, 0)
			sp(ctx)
			tok(ctx, "then")
			printBlockBody(ctx, cur.thenbody, true)
			local eb = cur.elsebody
			if eb == nil then
				break
			end
			local ebNode = assertNode(eb, "AstStatIf.elsebody")
			if ebNode.type == "AstStatIf" then
				cur = ebNode
				isFirst = false
			else
				tok(ctx, "else")
				printBlockBody(ctx, ebNode, true)
				break
			end
		end
		tok(ctx, "end")
		for i = #visitedChain, 1, -1 do
			leaveNode(ctx, visitedChain[i])
		end
	elseif kind == "AstStatWhile" then
		tok(ctx, "while")
		sp(ctx)
		if node.conditionLocal ~= nil then
			printConditionLocal(ctx, node.conditionLocal, "AstStatWhile.conditionLocal")
		end
		printExpr(ctx, node.condition, 0)
		sp(ctx)
		tok(ctx, "do")
		printBlockBody(ctx, node.body, true)
		tok(ctx, "end")
	elseif kind == "AstStatRepeat" then
		tok(ctx, "repeat")
		printBlockBody(ctx, node.body, true)
		tok(ctx, "until")
		sp(ctx)
		printExpr(ctx, node.condition, 0)
	elseif kind == "AstStatBreak" then
		tok(ctx, "break")
	elseif kind == "AstStatContinue" then
		tok(ctx, "continue")
	elseif kind == "AstStatReturn" then
		tok(ctx, "return")
		local list = optList(node.list, "AstStatReturn.list")
		if #list > 0 then
			sp(ctx)
			for i = 1, #list do
				if i > 1 then
					tok(ctx, ",")
					sp(ctx)
				end
				printExpr(ctx, list[i], 0)
			end
		end
	elseif kind == "AstStatExpr" then
		printExpr(ctx, node.expr, 0)
	elseif kind == "AstStatLocal" then
		local vars = optList(node.vars, "AstStatLocal.vars")
		if #vars == 0 then
			fail("Ast.print AstStatLocal requires at least one variable")
		end
		if node.isExported == true then
			tok(ctx, "export")
			sp(ctx)
		end
		tok(ctx, if node.isConst == true then "const" else "local")
		sp(ctx)
		for i = 1, #vars do
			if i > 1 then
				tok(ctx, ",")
				sp(ctx)
			end
			printBinding(ctx, vars[i], "AstStatLocal.vars")
		end
		local values = optList(node.values, "AstStatLocal.values")
		if #values > 0 then
			sp(ctx)
			tok(ctx, "=")
			sp(ctx)
			for i = 1, #values do
				if i > 1 then
					tok(ctx, ",")
					sp(ctx)
				end
				printExpr(ctx, values[i], 0)
			end
		end
	elseif kind == "AstStatFor" then
		tok(ctx, "for")
		sp(ctx)
		printBinding(ctx, node.var, "AstStatFor.var")
		sp(ctx)
		tok(ctx, "=")
		sp(ctx)
		printExpr(ctx, node.from, 0)
		tok(ctx, ",")
		sp(ctx)
		printExpr(ctx, node.to, 0)
		if node.step ~= nil then
			tok(ctx, ",")
			sp(ctx)
			printExpr(ctx, node.step, 0)
		end
		sp(ctx)
		tok(ctx, "do")
		printBlockBody(ctx, node.body, true)
		tok(ctx, "end")
	elseif kind == "AstStatForIn" then
		local vars = optList(node.vars, "AstStatForIn.vars")
		local values = optList(node.values, "AstStatForIn.values")
		if #vars == 0 or #values == 0 then
			fail("Ast.print AstStatForIn requires non-empty vars and values")
		end
		tok(ctx, "for")
		sp(ctx)
		for i = 1, #vars do
			if i > 1 then
				tok(ctx, ",")
				sp(ctx)
			end
			printBinding(ctx, vars[i], "AstStatForIn.vars")
		end
		sp(ctx)
		tok(ctx, "in")
		sp(ctx)
		for i = 1, #values do
			if i > 1 then
				tok(ctx, ",")
				sp(ctx)
			end
			printExpr(ctx, values[i], 0)
		end
		sp(ctx)
		tok(ctx, "do")
		printBlockBody(ctx, node.body, true)
		tok(ctx, "end")
	elseif kind == "AstStatAssign" then
		local vars = optList(node.vars, "AstStatAssign.vars")
		local values = optList(node.values, "AstStatAssign.values")
		if #vars == 0 or #values == 0 then
			fail("Ast.print AstStatAssign requires non-empty vars and values")
		end
		for i = 1, #vars do
			if i > 1 then
				tok(ctx, ",")
				sp(ctx)
			end
			printExpr(ctx, vars[i], 0)
		end
		sp(ctx)
		tok(ctx, "=")
		sp(ctx)
		for i = 1, #values do
			if i > 1 then
				tok(ctx, ",")
				sp(ctx)
			end
			printExpr(ctx, values[i], 0)
		end
	elseif kind == "AstStatCompoundAssign" then
		local op = COMPOUND_OPS[node.op]
		if op == nil then
			fail(`Ast.print unknown AstStatCompoundAssign.op: {tostring(node.op)}`)
		end
		printExpr(ctx, node.var, 0)
		sp(ctx)
		tok(ctx, op)
		sp(ctx)
		printExpr(ctx, node.value, 0)
	elseif kind == "AstStatFunction" then
		local fn = assertNode(node.func, "AstStatFunction.func")
		if fn.type ~= "AstExprFunction" then
			fail(`Ast.print expected AstExprFunction for AstStatFunction.func, got {fn.type}`)
		end
		enterNode(ctx, fn)
		printAttributes(ctx, fn.attributes, true)
		tok(ctx, "function")
		sp(ctx)
		printFuncName(ctx, node.name)
		printFunctionBody(ctx, fn)
		leaveNode(ctx, fn)
	elseif kind == "AstStatLocalFunction" then
		local name = node.name
		if type(name) ~= "table" or (name.type ~= nil and name.type ~= "AstLocal") then
			fail("Ast.print expected AstLocal for AstStatLocalFunction.name")
		end
		local fn = assertNode(node.func, "AstStatLocalFunction.func")
		if fn.type ~= "AstExprFunction" then
			fail(`Ast.print expected AstExprFunction for AstStatLocalFunction.func, got {fn.type}`)
		end
		enterNode(ctx, fn)
		printAttributes(ctx, fn.attributes, true)
		if name.isExported == true then
			tok(ctx, "export")
			sp(ctx)
		elseif node.isConst == true or name.isConst == true then
			tok(ctx, "const")
			sp(ctx)
		else
			tok(ctx, "local")
			sp(ctx)
		end
		tok(ctx, "function")
		sp(ctx)
		tok(ctx, assertIdent(name.name, "AstStatLocalFunction.name"))
		printFunctionBody(ctx, fn)
		leaveNode(ctx, fn)
	elseif kind == "AstStatTypeAlias" then
		if node.exported == true then
			tok(ctx, "export")
			sp(ctx)
		end
		tok(ctx, "type")
		sp(ctx)
		tok(ctx, assertIdent(node.name, "AstStatTypeAlias.name"))
		printGenerics(ctx, node.generics, node.genericPacks)
		sp(ctx)
		tok(ctx, "=")
		sp(ctx)
		printType(ctx, node.value, false)
	elseif kind == "AstStatTypeFunction" then
		if node.exported == true then
			tok(ctx, "export")
			sp(ctx)
		end
		tok(ctx, "type")
		sp(ctx)
		tok(ctx, "function")
		sp(ctx)
		tok(ctx, assertIdent(node.name, "AstStatTypeFunction.name"))
		local fn = assertNode(node.body, "AstStatTypeFunction.body")
		if fn.type ~= "AstExprFunction" then
			fail(`Ast.print expected AstExprFunction for AstStatTypeFunction.body, got {fn.type}`)
		end
		enterNode(ctx, fn)
		printFunctionBody(ctx, fn)
		leaveNode(ctx, fn)
	elseif kind == "AstStatDeclareGlobal" then
		tok(ctx, "declare")
		sp(ctx)
		tok(ctx, assertIdent(node.name, "AstStatDeclareGlobal.name"))
		tok(ctx, ":")
		sp(ctx)
		printType(ctx, node.luauType, false)
	elseif kind == "AstStatDeclareFunction" then
		printAttributes(ctx, node.attributes, true)
		tok(ctx, "declare")
		sp(ctx)
		tok(ctx, "function")
		sp(ctx)
		tok(ctx, assertIdent(node.name, "AstStatDeclareFunction.name"))
		printGenerics(ctx, node.generics, node.genericPacks)
		tok(ctx, "(")
		printTypeListArgs(ctx, node.params, node.paramNames, true, false)
		tok(ctx, "):")
		sp(ctx)
		printTypePack(ctx, node.retTypes, false)
	elseif kind == "AstStatDeclareExternType" then
		tok(ctx, "declare")
		sp(ctx)
		tok(ctx, "extern")
		sp(ctx)
		tok(ctx, "type")
		sp(ctx)
		tok(ctx, assertIdent(node.name, "AstStatDeclareExternType.name"))
		if node.superName ~= nil then
			sp(ctx)
			tok(ctx, "extends")
			sp(ctx)
			tok(ctx, assertIdent(node.superName, "AstStatDeclareExternType.superName"))
		end
		sp(ctx)
		tok(ctx, "with")
		local props = optList(node.props, "AstStatDeclareExternType.props")
		local indexer = node.indexer
		ctx.level += 1
		for i = 1, #props do
			nl(ctx)
			printDeclaredExternProp(ctx, props[i])
		end
		if indexer ~= nil then
			nl(ctx)
			local idx = assertNode(indexer, "AstTableIndexer")
			if idx.type ~= "AstTableIndexer" then
				fail(`Ast.print expected AstTableIndexer, got {idx.type}`)
			end
			printTableIndexer(ctx, idx)
		end
		ctx.level -= 1
		if #props > 0 or indexer ~= nil then
			nl(ctx)
		else
			sp(ctx)
		end
		tok(ctx, "end")
	elseif kind == "AstStatClass" then
		local mod = if node.declModifier == nil then "None" else node.declModifier
		if mod == "Local" then
			tok(ctx, "local")
			sp(ctx)
		elseif mod == "Const" then
			tok(ctx, "const")
			sp(ctx)
		elseif mod == "Export" then
			tok(ctx, "export")
			sp(ctx)
		elseif mod ~= "None" then
			fail(`Ast.print invalid AstStatClass.declModifier: {tostring(mod)}`)
		end
		if node.open == true then
			tok(ctx, "open")
			sp(ctx)
		end
		tok(ctx, "class")
		sp(ctx)
		if mod == "None" then
			printFuncName(ctx, node.exprName)
		else
			local loc = node.localName
			if type(loc) ~= "table" then
				fail("Ast.print expected AstLocal for AstStatClass.localName")
			end
			tok(ctx, assertIdent(loc.name, "AstStatClass.localName"))
		end
		if node.super ~= nil then
			sp(ctx)
			tok(ctx, "extends")
			sp(ctx)
			printExpr(ctx, node.super, 0)
		end
		local members = optList(node.members, "AstStatClass.members")
		ctx.level += 1
		for i = 1, #members do
			nl(ctx)
			printClassMember(ctx, members[i])
		end
		ctx.level -= 1
		if #members > 0 then
			nl(ctx)
		else
			sp(ctx)
		end
		tok(ctx, "end")
	else
		fail(`Ast.print unknown statement node: {kind}`)
	end
	leaveNode(ctx, node)
end

local STAT_KINDS: { [string]: boolean } = {
	AstStatBlock = true,
	AstStatIf = true,
	AstStatWhile = true,
	AstStatRepeat = true,
	AstStatBreak = true,
	AstStatContinue = true,
	AstStatReturn = true,
	AstStatExpr = true,
	AstStatLocal = true,
	AstStatFor = true,
	AstStatForIn = true,
	AstStatAssign = true,
	AstStatCompoundAssign = true,
	AstStatFunction = true,
	AstStatLocalFunction = true,
	AstStatTypeAlias = true,
	AstStatTypeFunction = true,
	AstStatDeclareGlobal = true,
	AstStatDeclareFunction = true,
	AstStatDeclareExternType = true,
	AstStatClass = true,
	AstStatError = true,
}

local TYPE_KINDS: { [string]: boolean } = {
	AstTypeReference = true,
	AstTypeTable = true,
	AstTypeFunction = true,
	AstTypeTypeof = true,
	AstTypeOptional = true,
	AstTypeUnion = true,
	AstTypeIntersection = true,
	AstTypeError = true,
	AstTypeSingletonBool = true,
	AstTypeSingletonString = true,
	AstTypeGroup = true,
}

local function printRoot(ctx: Context, node: AstTable)
	local kind = node.type
	if STAT_KINDS[kind] then
		printStat(ctx, node, true)
	elseif TYPE_PACK_KINDS[kind] then
		printTypePack(ctx, node, false)
	elseif TYPE_KINDS[kind] then
		printType(ctx, node, false)
	elseif kind == "AstAttr" then
		printAttr(ctx, node)
	elseif kind == "AstTableProp" then
		printTableProp(ctx, node)
	elseif kind == "AstTableIndexer" then
		printTableIndexer(ctx, node)
	elseif kind == "AstDeclaredExternTypeProperty" then
		printDeclaredExternProp(ctx, node)
	elseif kind == "AstClassProperty" or kind == "AstClassMethod" then
		printClassMember(ctx, node)
	elseif kind == "AstGenericType" then
		printGenerics(ctx, { node }, nil)
	elseif kind == "AstGenericTypePack" then
		printGenerics(ctx, nil, { node })
	elseif kind == "AstArgumentName" then
		tok(ctx, assertIdent(node.name, "AstArgumentName.name"))
	elseif kind == "AstLocal" then
		printBinding(ctx, node, "AstLocal")
	else
		printExpr(ctx, node, 0)
	end
end

local function validateOptions(options: PrintOptions?): (string, string, boolean)
	if options == nil then
		return "\t", "\n", false
	end
	local raw: any = options
	if type(raw) ~= "table" then
		fail("Ast.print expected options to be a table")
	elseif getmetatable(raw) ~= nil then
		fail("Ast.print expected options to be a plain table without a metatable")
	end
	for key, val in raw :: { [any]: any } do
		local expected = ALLOWED_OPTIONS[key]
		if expected == nil then
			fail(`Unknown PrintOptions key '{tostring(key)}'{Suggest.hint(key, ALLOWED_OPTIONS :: any)}`)
		end
		if type(val) ~= expected then
			fail(`PrintOptions.{key} expected {expected}, got {type(val)}`)
		end
	end
	local indent = if options.indent ~= nil then options.indent else "\t"
	local newline = if options.newline ~= nil then options.newline else "\n"
	if string.find(indent, "[^ \t]") ~= nil then
		fail("PrintOptions.indent must contain only spaces or tabs")
	elseif string.find(newline, "[^\r\n]") ~= nil then
		fail("PrintOptions.newline must contain only CR/LF characters")
	end
	local compact = options.compact == true
	return indent, newline, compact
end

local AstPrinter = {}

function AstPrinter.printNode(node: AstTable, options: PrintOptions?): string
	if type(node) ~= "table" or type(node.type) ~= "string" then
		fail("Ast.print expected an AstTable or ParseResult")
	end
	local indent, newline, compact = validateOptions(options)
	local ctx: Context = {
		out = {},
		n = 0,
		lastByte = 0,
		indent = indent,
		newline = newline,
		compact = compact,
		level = 0,
		indents = { [0] = "" },
		visiting = {},
		depth = 0,
	}
	printRoot(ctx, node)
	return table.concat(ctx.out)
end

return table.freeze(AstPrinter)
