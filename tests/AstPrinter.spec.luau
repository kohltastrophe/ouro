--!strict
-- Comprehensive unit, mutation, round-trip, property, and error tests for `Ouro.Ast.print`.
local Ast = require("../src/Ast")
local Ouro = require("../")
local Parser = require("../src/Internal/Parser")
local PropertyGen = require("./PropertyGen")
local sert = require("@sert") :: any

local describe = sert.describe
local test = sert.test
local expect = sert

local STRIP_KEYS: { [string]: boolean } = {
	start = true,
	finish = true,
	nameStart = true,
	nameFinish = true,
	indexStart = true,
	indexFinish = true,
	argStart = true,
	argFinish = true,
	prefixStart = true,
	prefixFinish = true,
	accessStart = true,
	constKeywordBegin = true,
	qualifierStart = true,
	qualifierFinish = true,
	typeColonStart = true,
	typeColonFinish = true,
	functionKeywordStart = true,
	functionKeywordFinish = true,
	varargLocation = true,
	hasThen = true,
	hasElse = true,
	hasDo = true,
	hasIn = true,
	hasEnd = true,
	parseResult = true,
	debugname = true,
}

local function normalizeAst(val: any): any
	if type(val) ~= "table" then
		return val
	end
	local out: { [any]: any } = {}
	for k, v in val do
		if not STRIP_KEYS[k] then
			if k == "hasParameterList" and v == false then
				continue
			end
			out[k] = normalizeAst(v)
		end
	end
	return out
end

local function deepEqual(a: any, b: any, path: string): (boolean, string?)
	if a == b then
		return true, nil
	end
	if type(a) ~= type(b) then
		return false, `{path}: type mismatch ({type(a)} vs {type(b)})`
	end
	if type(a) == "number" and a ~= a and b ~= b then
		return true, nil
	end
	if type(a) ~= "table" then
		return false, `{path}: {tostring(a)} ~= {tostring(b)}`
	end
	for k, v in a do
		local ok, err = deepEqual(v, b[k], `{path}.{tostring(k)}`)
		if not ok then
			return false, err
		end
	end
	for k in b do
		if a[k] == nil then
			return false, `{path}.{tostring(k)}: unexpected key in second value`
		end
	end
	return true, nil
end

local function assertRoundTrip(source: string, parseOpts: Ouro.ParseOptions?)
	local first = Parser.parse(source, parseOpts)
	expect(#first.diagnostics == 0, `source failed to parse:\n{source}\n{first:formatDiagnostics()}`)
	local expected = normalizeAst(Ast.toTables(first))

	local modes: { Ouro.PrintOptions } = { {}, { compact = true } }
	for _, printOpts in modes do
		local printed = Ast.print(first, printOpts)
		local reparsed = Parser.parse(printed, parseOpts)
		expect(
			#reparsed.diagnostics == 0,
			`printed failed to reparse (compact={tostring(printOpts.compact)}):\nsource:\n{source}\nprinted:\n{printed}\n{reparsed:formatDiagnostics()}`
		)
		local actual = normalizeAst(Ast.toTables(reparsed))
		local ok, err = deepEqual(expected, actual, "root")
		expect(
			ok,
			`AST mismatch (compact={tostring(printOpts.compact)}): {tostring(err)}\nsource:\n{source}\nprinted:\n{printed}`
		)
	end
end

local function assertError(fn: () -> any, pattern: string)
	local ok, err = pcall(fn)
	expect(not ok, `expected error matching '{pattern}', but succeeded`)
	expect(
		string.find(tostring(err), pattern, 1, true) ~= nil,
		`expected error containing '{pattern}', got: {tostring(err)}`
	)
end

describe("AstPrinter", function()
	test.each({
		"",
		"local x",
		"local x, y = 1, 2",
		"local a: number, b: f<number> = f(), ...",
		"const x = 1",
		"const a: number, b: string = 1, 'ok'",
		"a.b[c], x = 1, 2",
		"a += 1; b -= 2; c *= 3; d /= 4; e //= 5; f %= 6; g ^= 7; h ..= 'x'",
		"f()",
		"f({ 1, foo = 2, [x] = 3 })",
		"f('foo')",
		"a:b(1, 2)",
		"local x = { 1, 2, foo = function() end, [f()] = 3 }",
		"do local x = 1; f(x) end",
		"do end",
		"while f() do if x then break end continue end",
		"repeat local x = f() until x > 0",
		"for i = 1, 10 do f(i) end",
		"for i: number = 1, 10, 2 do f(i) end",
		"for k: string, v: any in pairs(t) do print(k, v) end",
		"if x then f() elseif y then g() else h() end",
		"if x then f() end",
		"function a.b:c(x: number, ...: string): (number, string) return x, ... end",
		"function f() return end",
		"local function f(n) if n == 0 then return 1 end return f(n - 1) end",
		"const function f() return f end",
		"local f = function<T, U...>(x: T, ...: U...): (T, U...) return x, ... end",
		"local x = if a then b elseif c then d else e",
		"return -2 ^ 3 ^ 4, (-2) ^ 3, 2 ^ -3, a .. b .. c, (a .. b) .. c",
		"return a - b - c, a - (b - c), a or b and c, (a or b) and c, #a * 2",
		"return not a :: number, (not a) :: number, (a :: number) :: any",
		"return (f()), (if a then b else c) + d, a and (if b then c else d)",
		"return a + if b then c else d",
		"return (a + if b then c else d) * e",
		"return not if a then b else c",
		"local f: (string) -> () & (number) -> ()",
		"local f: (string) -> (string, number) & (number) -> (number, string)",
		"local f: (string) -> (string) & (number) -> (number)",
		"return `a{foo}b{bar}c`",
		"return `a{ { x = `b{c}d` } }e`",
		"return `plain\\`\\{text`",
		"@native function f() end",
		"@[native, deprecated({ reason = 'x', use = 'f' })] local function f() end",
		"local f = @native function() return 1 end",
		"local x = foo<<number, string>>",
		"local x = a:b<<number>>(1)",
		"local x = a; (f)()",
		"a = b; (c).d = 1",
		"f(); (g)()",
		"repeat f() until x; (g)()",
		"a += 1; (g)()",
		"return a - -b, 1 .. x, a // b",
		"type T = { x: number, read y: string, write z: boolean, ['a-b']: nil, [number]: any }",
		"type Empty = {}",
		"export type Map<K = string, V... = (number, boolean)> = (a: K, V...) -> (K, V...)",
		"type U = number? | string | (() -> ())? | (number & string)",
		"type I = (number | string) & { a: number } & (() -> ())",
		"type LeadU = | number",
		"type LeadI = & number",
		"type Mod = Foo.Bar<number, (string, boolean), ...any, T...>",
		"type Lit = true | false | 'hello' | typeof(1 + 2)",
		"type F = <T, U...>(x: T, ...number) -> ()",
		"type F2 = (number) -> ...string",
		"type F3 = (number) -> U...",
		"type F4 = (number) -> (number)",
		"type function id(t) return t end",
		"export type function id2(t) return t end",
		"local x: Foo<number> = 1",
		"local f = function(...: number) return ... end",
		"local f = function(...) return ... end",
	})("round-trips runtime and type syntax", function(source)
		assertRoundTrip(source)
	end)

	test.each({
		"export local x = 1",
		"export const y = 2",
		"export function f(a: number): number return a end",
		"if local x = f() then return x elseif const y: number = g() then return y end",
		"while local x = next(t) do f(x) end",
		"while const x: number = f() do g(x) end",
		"return if local x = f() then x elseif const y = g() then y else 0",
		"class Foo public x: number private _y: string public function get(self) return self._y end private function _step(self) end end",
		"local open class Bar extends Foo public z end",
		"const class Baz end",
		"export class Qux end",
		"local f = function() local x = 1; class Inner end end",
	})("round-trips experimental syntax", function(source)
		assertRoundTrip(source, { profile = "experimental" })
	end)

	test.each({
		"declare foo: number",
		"declare foo: @native (x: number) -> ()",
		"declare function bar<T, U...>(a: T, ...: U...): (T, U...)",
		"@deprecated declare function old(x: number, ...: string): ()",
		"declare extern type Base with read id: number write tag: string ['bad-key']: boolean [number]: any end",
		"declare extern type Child extends Base with @native function run(self, a: number, ...: string): boolean end",
		"declare extern type Empty with end",
	})("round-trips declaration syntax", function(source)
		assertRoundTrip(source, { allowDeclarationSyntax = true })
	end)

	test("prints mutated AstTable and reflects edits", function()
		local parsed = Ouro.parse("local oldName = 10\nreturn oldName + 32")
		local tree = assert(Ouro.Ast.toTables(parsed))
		tree.body[1].vars[1].name = "newName"
		tree.body[1].values[1].value = 20
		tree.body[2].list[1].left["local"].name = "newName"
		table.insert(tree.body, 2, {
			type = "AstStatAssign",
			vars = { { type = "AstExprGlobal", global = "newName" } },
			values = {
				{
					type = "AstExprBinary",
					op = "Mul",
					left = {
						type = "AstExprBinary",
						op = "Add",
						left = { type = "AstExprGlobal", global = "newName" },
						right = { type = "AstExprConstantNumber", value = 1 },
					},
					right = { type = "AstExprConstantNumber", value = 2 },
				},
			},
		})
		local printed = Ouro.Ast.print(tree)
		sert.eq(printed, "local newName = 20\nnewName = (newName + 1) * 2\nreturn newName + 32")
		local ok, value = Ouro.run(printed, { preset = "strict" })
		expect(ok and value == 74)
	end)

	test("prints hand-built minimal AstTables without spans or optional lists", function()
		local block: Ouro.AstTable = {
			type = "AstStatBlock",
			body = {
				{
					type = "AstStatLocal",
					vars = { { name = "x" } },
				},
				{
					type = "AstStatExpr",
					expr = {
						type = "AstExprCall",
						func = { type = "AstExprGlobal", global = "f" },
					},
				},
				{
					type = "AstStatReturn",
				},
			},
		}
		sert.eq(Ouro.Ast.print(block), "local x\nf()\nreturn")
		sert.eq(Ouro.Ast.print(block, { compact = true }), "local x f()return")
	end)

	test("handles PrintOptions indent, newline, and compact", function()
		local parsed = Ouro.parse("if a then\n\treturn 1\nend")
		sert.eq(Ouro.Ast.print(parsed, {}), "if a then\n\treturn 1\nend")
		sert.eq(Ouro.Ast.print(parsed, { indent = "  ", newline = "\r\n" }), "if a then\r\n  return 1\r\nend")
		sert.eq(Ouro.Ast.print(parsed, { compact = true }), "if a then return 1 end")
	end)

	test("falls back to bracket syntax for non-identifier property and record keys", function()
		local parsed = Ouro.parse("local t = { a = 1 }\nlocal v: { a: number } = t\nreturn t.a")
		local tree = assert(Ouro.Ast.toTables(parsed))
		tree.body[1].values[1].items[1].key.value = "end"
		tree.body[2].vars[1].luauType.props[1].name = "foo-bar"
		tree.body[3].list[1].index = "123-bad"
		local printed = Ouro.Ast.print(tree)
		sert.eq(printed, 'local t = { ["end"] = 1 }\nlocal v: { ["foo-bar"]: number } = t\nreturn t["123-bad"]')
		local reparsed = Ouro.parse(printed)
		expect(reparsed.status == "ok", reparsed:formatDiagnostics())
	end)

	test("parenthesizes non-prefix call and index bases and method calls", function()
		local expr: Ouro.AstTable = {
			type = "AstExprCall",
			self = true,
			func = {
				type = "AstExprIndexName",
				expr = { type = "AstExprConstantString", value = "hi" },
				index = "upper",
				op = ".",
			},
		}
		sert.eq(Ouro.Ast.print(expr), '("hi"):upper()')

		local iife: Ouro.AstTable = {
			type = "AstExprCall",
			func = {
				type = "AstExprFunction",
				body = { type = "AstStatBlock", body = {} },
			},
		}
		sert.eq(Ouro.Ast.print(iife), "(function() end)()")
		local ok, val = Ouro.eval(Ouro.Ast.print(expr), { preset = "strict" })
		expect(ok and val == "HI")

		-- Synthesized unparenthesized function type inside union wraps when followed by `|`
		local fnUnion: Ouro.AstTable = {
			type = "AstTypeUnion",
			types = {
				{
					type = "AstTypeFunction",
					argTypes = { type = "AstTypeList", types = {} },
					returnTypes = {
						type = "AstTypePackExplicit",
						typeList = { type = "AstTypeList", types = { { type = "AstTypeReference", name = "number" } } },
					},
				},
				{ type = "AstTypeReference", name = "string" },
			},
		}
		sert.eq(Ouro.Ast.print(fnUnion), "(() -> number) | string")

		-- Synthesized left-associative binary with trailing if-else parenthesizes inner if-else
		local trailingIfLeft: Ouro.AstTable = {
			type = "AstExprBinary",
			op = "Add",
			left = {
				type = "AstExprBinary",
				op = "Add",
				left = { type = "AstExprGlobal", global = "a" },
				right = {
					type = "AstExprIfElse",
					condition = { type = "AstExprGlobal", global = "b" },
					trueExpr = { type = "AstExprGlobal", global = "c" },
					falseExpr = { type = "AstExprGlobal", global = "d" },
				},
			},
			right = { type = "AstExprGlobal", global = "e" },
		}
		sert.eq(Ouro.Ast.print(trailingIfLeft), "a + (if b then c else d) + e")
	end)

	test("round-trips tricky strings, control bytes, and interpolated strings", function()
		local raw = 'a"b\\c\a\b\f\n\r\t\v\0001\000a\127\255'
		local node: Ouro.AstTable = { type = "AstExprConstantString", value = raw }
		local printed = Ouro.Ast.print(node)
		local parsed = Ouro.parseExpression(printed, { requireEOF = true })
		expect(parsed.status == "ok", parsed:formatDiagnostics())
		local tbl = assert(Ouro.Ast.toTables(parsed))
		sert.eq(tbl.value, raw)

		local interp: Ouro.AstTable = {
			type = "AstExprInterpString",
			strings = { "pre`{\0001", "post\n\\" },
			expressions = { { type = "AstExprTable", items = {} } },
		}
		local printedInterp = Ouro.Ast.print(interp, { compact = true })
		local parsedInterp = Ouro.parseExpression(printedInterp, { requireEOF = true })
		expect(parsedInterp.status == "ok", parsedInterp:formatDiagnostics())
		local interpTbl = assert(Ouro.Ast.toTables(parsedInterp))
		sert.eq(interpTbl.strings[1], "pre`{\0001")
		sert.eq(interpTbl.strings[2], "post\n\\")
	end)

	test("formats edge-case numbers safely across precedence levels", function()
		local function numNode(v: number): Ouro.AstTable
			return { type = "AstExprConstantNumber", value = v }
		end
		sert.eq(Ouro.Ast.print(numNode(0)), "0")
		sert.eq(Ouro.Ast.print(numNode(-0)), "-0")
		sert.eq(Ouro.Ast.print(numNode(-5)), "-5")
		sert.eq(Ouro.Ast.print(numNode(9007199254740992)), "9007199254740992")
		sert.eq(Ouro.Ast.print(numNode(math.huge)), "1 / 0")
		sert.eq(Ouro.Ast.print(numNode(-math.huge)), "-1 / 0")
		sert.eq(Ouro.Ast.print(numNode(0 / 0)), "0 / 0")

		local piStr = Ouro.Ast.print(numNode(math.pi))
		sert.eq(tonumber(piStr), math.pi)
		local tiny = 1 / 3 + 1e-16
		sert.eq(tonumber(Ouro.Ast.print(numNode(tiny))), tiny)

		local powNeg: Ouro.AstTable = {
			type = "AstExprBinary",
			op = "Pow",
			left = numNode(-5),
			right = numNode(2),
		}
		sert.eq(Ouro.Ast.print(powNeg), "(-5) ^ 2")
		local powInf: Ouro.AstTable = {
			type = "AstExprBinary",
			op = "Pow",
			left = numNode(math.huge),
			right = numNode(2),
		}
		sert.eq(Ouro.Ast.print(powInf), "(1 / 0) ^ 2")
		local powNegInf: Ouro.AstTable = {
			type = "AstExprBinary",
			op = "Pow",
			left = numNode(-math.huge),
			right = numNode(2),
		}
		sert.eq(Ouro.Ast.print(powNegInf), "(-1 / 0) ^ 2")
		local powNan: Ouro.AstTable = {
			type = "AstExprBinary",
			op = "Pow",
			left = numNode(0 / 0),
			right = numNode(2),
		}
		sert.eq(Ouro.Ast.print(powNan), "(0 / 0) ^ 2")
	end)

	test("prints standalone expression, type, type-pack, and auxiliary nodes", function()
		sert.eq(Ouro.Ast.print(Ouro.parseExpression("a + b * c")), "a + b * c")
		sert.eq(Ouro.Ast.print(Ouro.parseType("number | string?")), "number | string?")
		sert.eq(
			Ouro.Ast.print({
				type = "AstTypePackVariadic",
				variadicType = { type = "AstTypeReference", name = "number" },
			}),
			"...number"
		)
		sert.eq(Ouro.Ast.print({ type = "AstTypePackGeneric", genericName = "T" }), "T...")
		sert.eq(
			Ouro.Ast.print({
				type = "AstTypePackExplicit",
				typeList = {
					type = "AstTypeList",
					types = { { type = "AstTypeReference", name = "number" } },
				},
			}),
			"number"
		)
		sert.eq(
			Ouro.Ast.print({
				type = "AstTypePackExplicit",
				typeList = {
					type = "AstTypeList",
					types = {
						{
							type = "AstTypePackVariadic",
							variadicType = { type = "AstTypeReference", name = "number" },
						},
					},
				},
			}),
			"(...number)"
		)
		sert.eq(Ouro.Ast.print({ type = "AstAttr", name = "native" }), "@native")
		sert.eq(
			Ouro.Ast.print({
				type = "AstTableProp",
				name = "x",
				access = "read",
				propType = { type = "AstTypeReference", name = "number" },
			}),
			"read x: number"
		)
		sert.eq(
			Ouro.Ast.print({
				type = "AstTableIndexer",
				access = "write",
				indexType = { type = "AstTypeReference", name = "string" },
				resultType = { type = "AstTypeReference", name = "number" },
			}),
			"write [string]: number"
		)
		sert.eq(
			Ouro.Ast.print({
				type = "AstDeclaredExternTypeProperty",
				name = "id",
				luauType = { type = "AstTypeReference", name = "number" },
			}),
			"id: number"
		)
		sert.eq(
			Ouro.Ast.print({
				type = "AstClassProperty",
				name = "x",
				access = "Public",
				luauType = { type = "AstTypeReference", name = "number" },
			}),
			"public x: number"
		)
		sert.eq(
			Ouro.Ast.print({
				type = "AstClassMethod",
				functionName = "go",
				["function"] = { type = "AstExprFunction", body = { type = "AstStatBlock", body = {} } },
			}),
			"function go() end"
		)
		sert.eq(Ouro.Ast.print({ type = "AstGenericType", name = "T" }), "<T>")
		sert.eq(Ouro.Ast.print({ type = "AstGenericTypePack", name = "U" }), "<U...>")
		sert.eq(Ouro.Ast.print({ type = "AstArgumentName", name = "arg" }), "arg")
		sert.eq(
			Ouro.Ast.print({
				type = "AstLocal",
				name = "v",
				luauType = { type = "AstTypeReference", name = "boolean" },
			}),
			"v: boolean"
		)
		sert.eq(Ouro.Ast.print({ type = "AstTypeOptional" }), "?")
		sert.eq(
			Ouro.Ast.print({
				type = "AstExprFunction",
				vararg = true,
				varargAnnotation = { type = "AstTypeReference", name = "number" },
				returnAnnotation = { type = "AstTypeReference", name = "number" },
				body = { type = "AstStatBlock", body = {} },
			}),
			"function(...: number): number end"
		)
	end)

	test("property: generated arithmetic expressions round-trip AST and evaluation", function()
		PropertyGen.check("ast-printer-arith", PropertyGen.Gen.luauArithExpr(4), function(expr: string)
			local src = `return {expr}`
			local parsed = Parser.parse(src)
			if parsed.status ~= "ok" then
				return true
			end
			assertRoundTrip(src)
			local ok1, v1 = Ouro.eval(expr, { preset = "strict" })
			local printed = Ast.print(Parser.parseExpression(expr), { compact = true })
			local ok2, v2 = Ouro.eval(printed, { preset = "strict" })
			expect(ok1 == ok2, `eval status mismatch for {expr} vs {printed}`)
			if ok1 and type(v1) == "number" and type(v2) == "number" then
				expect(v1 == v2 or (v1 ~= v1 and v2 ~= v2), `eval value mismatch: {v1} vs {v2} for {expr} vs {printed}`)
			end
			return true
		end, { trials = 60, seed = 20261210 })
	end)

	test("property: arbitrary byte strings round-trip in quoted and interpolated strings", function()
		local byteGen = sert.gen.list(sert.gen.int(0, 255), 0, 32)
		PropertyGen.check("ast-printer-bytes", byteGen, function(bytes: { number })
			local chars = table.create(#bytes)
			for i = 1, #bytes do
				chars[i] = string.char(bytes[i])
			end
			local raw = table.concat(chars)
			local qPrinted = Ast.print({ type = "AstExprConstantString", value = raw })
			local qParsed = Parser.parseExpression(qPrinted, { requireEOF = true })
			expect(qParsed.status == "ok", `quoted failed: {qPrinted}`)
			local qTbl = assert(Ast.toTables(qParsed))
			sert.eq(qTbl.value, raw)

			local iPrinted = Ast.print({
				type = "AstExprInterpString",
				strings = { raw, raw },
				expressions = { { type = "AstExprConstantNumber", value = 1 } },
			}, { compact = true })
			local iParsed = Parser.parseExpression(iPrinted, { requireEOF = true })
			expect(iParsed.status == "ok", `interp failed: {iPrinted}`)
			local iTbl = assert(Ast.toTables(iParsed))
			sert.eq(iTbl.strings[1], raw)
			sert.eq(iTbl.strings[2], raw)
			return true
		end, { trials = 60, seed = 20261211 })
	end)

	test("rejects invalid inputs, options, error nodes, cycles, and malformed fields", function()
		assertError(function()
			return Ouro.Ast.print(123 :: any)
		end, "expected an AstTable or ParseResult")
		assertError(function()
			return Ouro.Ast.print({} :: any)
		end, "expected an AstTable or ParseResult")

		local cancelled = Ouro.parse("local x = 1", {
			checkpointInterval = 1,
			checkpoint = function()
				return false
			end,
		})
		assertError(function()
			return Ouro.Ast.print(cancelled)
		end, "root == 0")

		local okNode: Ouro.AstTable = { type = "AstExprConstantNil" }
		assertError(function()
			return Ouro.Ast.print(okNode, "bad" :: any)
		end, "options to be a table")
		assertError(function()
			return Ouro.Ast.print(okNode, { bogus = true } :: any)
		end, "Unknown PrintOptions key")
		assertError(function()
			return Ouro.Ast.print(okNode, { indent = 2 } :: any)
		end, "PrintOptions.indent expected string")
		assertError(function()
			return Ouro.Ast.print(okNode, { compact = "yes" } :: any)
		end, "PrintOptions.compact expected boolean")

		-- Error nodes
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprError" })
		end, "AstExprError")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatError" })
		end, "AstStatError")
		assertError(function()
			return Ouro.Ast.print({ type = "AstTypeError" })
		end, "AstTypeError")
		assertError(function()
			return Ouro.Ast.print(Ouro.parse("local x = 1 +"))
		end, "AstExprError")

		-- Cyclic graph & max depth
		local cyc: Ouro.AstTable = { type = "AstExprGroup" }
		cyc.expr = cyc
		assertError(function()
			return Ouro.Ast.print(cyc)
		end, "cyclic AST node")

		local deep: Ouro.AstTable = { type = "AstExprConstantNil" }
		for _ = 1, 1005 do
			deep = { type = "AstExprGroup", expr = deep }
		end
		assertError(function()
			return Ouro.Ast.print(deep)
		end, "maximum AST nesting depth")

		-- Invalid identifiers
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprGlobal", global = "end" })
		end, "invalid identifier")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprGlobal", global = "1bad" })
		end, "invalid identifier")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprGlobal", global = "a-b" })
		end, "invalid identifier")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprIndexName",
				expr = { type = "AstExprGlobal", global = "a" },
				index = "end",
				op = ":",
			})
		end, "invalid identifier")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprIndexName",
				expr = { type = "AstExprGlobal", global = "a" },
				index = "end",
				op = ".",
				privateAccess = true,
			})
		end, "invalid identifier")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatFunction",
				name = {
					type = "AstExprIndexName",
					expr = { type = "AstExprGlobal", global = "a" },
					index = "end",
					op = ".",
				},
				func = { type = "AstExprFunction", body = { type = "AstStatBlock", body = {} } },
			})
		end, "invalid identifier")

		-- Malformed AST nodes & fields
		assertError(function()
			return Ouro.Ast.print({ type = "NotARealNode" })
		end, "unknown expression node")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprConstantBool", value = "yes" })
		end, "expected boolean")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprConstantNumber", value = "1" })
		end, "expected number")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprConstantString", value = 1 })
		end, "expected string")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprLocal", ["local"] = "x" })
		end, "expected AstLocal table")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprIndexName",
				expr = { type = "AstExprGlobal", global = "a" },
				index = 1,
			})
		end, "expected string")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprIndexName",
				expr = { type = "AstExprGlobal", global = "a" },
				index = "b",
				op = "!",
			})
		end, "invalid AstExprIndexName.op")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprInstantiate",
				expr = { type = "AstExprGlobal", global = "f" },
				typeArguments = {},
			})
		end, "at least one typeArgument")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprTable", items = { "bad" } })
		end, "expected AstExprTableItem")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprTable",
				items = { { kind = "record", key = { type = "AstExprConstantNumber", value = 1 }, value = okNode } },
			})
		end, "expected AstExprConstantString")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprTable",
				items = { { kind = "bogus", value = okNode } },
			})
		end, "unknown AstExprTableItem.kind")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprUnary", op = "Nope", expr = okNode })
		end, "unknown AstExprUnary.op")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprBinary", op = "Nope", left = okNode, right = okNode })
		end, "unknown AstExprBinary.op")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprInterpString", strings = { "a" }, expressions = { okNode } })
		end, "#strings == #expressions + 1")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprInterpString", strings = { 1 }, expressions = {} })
		end, "expected string")
		assertError(function()
			return Ouro.Ast.print({ type = "AstExprInterpString", strings = { "a", 2 }, expressions = { okNode } })
		end, "expected string")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatLocal", vars = {} })
		end, "at least one variable")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatForIn", vars = {}, values = {} })
		end, "non-empty vars and values")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatAssign", vars = {}, values = {} })
		end, "non-empty vars and values")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatCompoundAssign", op = "Nope", var = okNode, value = okNode })
		end, "unknown AstStatCompoundAssign.op")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatFunction",
				name = okNode,
				func = { type = "AstExprFunction", body = { type = "AstStatBlock", body = {} } },
			})
		end, "invalid AstStatFunction.name")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatFunction",
				name = { type = "AstExprGlobal", global = "f" },
				func = okNode,
			})
		end, "expected AstExprFunction")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatLocalFunction",
				name = "bad",
				func = { type = "AstExprFunction", body = { type = "AstStatBlock", body = {} } },
			})
		end, "expected AstLocal")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatLocalFunction",
				name = { type = "AstLocal", name = "f" },
				func = okNode,
			})
		end, "expected AstExprFunction")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatTypeFunction", name = "f", body = okNode })
		end, "expected AstExprFunction")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatClass", declModifier = "Bogus" })
		end, "invalid AstStatClass.declModifier")
		assertError(function()
			return Ouro.Ast.print({ type = "AstStatClass", declModifier = "Local", localName = "bad" })
		end, "expected AstLocal")
		assertError(function()
			return Ouro.Ast.print({ type = "AstClassProperty", name = "x", access = "Bad" })
		end, "invalid AstClassProperty.access")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstClassMethod",
				functionName = "m",
				access = "Bad",
				["function"] = { type = "AstExprFunction", body = { type = "AstStatBlock", body = {} } },
			})
		end, "invalid AstClassMethod.access")
		assertError(function()
			return Ouro.Ast.print({ type = "AstClassMethod", functionName = "m", ["function"] = okNode })
		end, "expected AstExprFunction")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatClass",
				declModifier = "Local",
				localName = { name = "C" },
				members = { okNode },
			})
		end, "unknown class member")
		assertError(function()
			return Ouro.Ast.print({ type = "AstTypeUnion", types = {} })
		end, "at least one type")
		assertError(function()
			return Ouro.Ast.print({ type = "AstTypeUnion", types = { { type = "AstTypeOptional" } } })
		end, "cannot start with AstTypeOptional")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstTypeUnion",
				types = { { type = "AstTypeOptional" }, { type = "AstTypeReference", name = "number" } },
			})
		end, "cannot start with AstTypeOptional")
		assertError(function()
			return Ouro.Ast.print({ type = "AstTypeIntersection", types = {} })
		end, "at least one type")
		assertError(function()
			return Ouro.Ast.print({ type = "AstTypeSingletonBool", value = "true" })
		end, "expected boolean")
		assertError(function()
			return Ouro.Ast.print({ type = "AstTypeSingletonString", value = 1 })
		end, "expected string")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstTableProp",
				name = 1,
				propType = { type = "AstTypeReference", name = "number" },
			})
		end, "expected string")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstTableProp",
				name = "a",
				access = "bad",
				propType = { type = "AstTypeReference", name = "number" },
			})
		end, "invalid access modifier")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstDeclaredExternTypeProperty",
				name = "a-b",
				access = "read",
				luauType = { type = "AstTypeReference", name = "number" },
			})
		end, "bracketed extern type property cannot have read/write access")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstDeclaredExternTypeProperty",
				name = "m",
				isMethod = true,
				luauType = { type = "AstTypeReference", name = "number" },
			})
		end, "expected AstTypeFunction")
		assertError(function()
			return Ouro.Ast.print({ type = "AstDeclaredExternTypeProperty", name = 1 })
		end, "expected string")
		assertError(function()
			return Ouro.Ast.print({ type = "AstTypePackExplicit", typeList = okNode })
		end, "expected AstTypeList")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstTypeTable",
				props = { okNode },
			})
		end, "expected AstTableProp")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstTypeTable",
				indexer = okNode,
			})
		end, "expected AstTableIndexer")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatDeclareExternType",
				name = "X",
				indexer = okNode,
			})
		end, "expected AstTableIndexer")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatBlock",
				body = "bad",
			})
		end, "expected list table")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprFunction",
				body = okNode,
			})
		end, "expected AstStatBlock")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatLocal",
				vars = { "bad" },
			})
		end, "expected AstLocal")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatIf",
				conditionLocal = "bad",
				condition = okNode,
				thenbody = { type = "AstStatBlock", body = {} },
			})
		end, "expected AstLocal")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprFunction",
				attributes = { okNode },
				body = { type = "AstStatBlock", body = {} },
			})
		end, "expected AstAttr")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprFunction",
				generics = { okNode },
				body = { type = "AstStatBlock", body = {} },
			})
		end, "expected AstGenericType")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprFunction",
				genericPacks = { okNode },
				body = { type = "AstStatBlock", body = {} },
			})
		end, "expected AstGenericTypePack")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstTypeFunction",
				argTypes = okNode,
				returnTypes = { type = "AstTypeReference", name = "number" },
			})
		end, "expected AstTypeList")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstTypeFunction",
				argTypes = { type = "AstTypeList", types = { { type = "AstTypeReference", name = "number" } } },
				argNames = { okNode },
				returnTypes = { type = "AstTypeReference", name = "number" },
			})
		end, "expected AstArgumentName")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatDeclareExternType",
				name = "E",
				props = { okNode },
			})
		end, "expected AstDeclaredExternTypeProperty")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprTypeAssertion",
				expr = okNode,
				annotation = okNode,
			})
		end, "unknown type node")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatBlock",
				body = { { type = "AstExprConstantNil" } },
			})
		end, "unknown statement node")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatFunction",
				name = {
					type = "AstExprIndexName",
					expr = { type = "AstExprGlobal", global = "a" },
					index = "b",
					op = "!",
				},
				func = { type = "AstExprFunction", body = { type = "AstStatBlock", body = {} } },
			})
		end, "invalid AstExprIndexName.op")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstStatFunction",
				name = { type = "AstExprLocal", ["local"] = "bad" },
				func = { type = "AstExprFunction", body = { type = "AstStatBlock", body = {} } },
			})
		end, "expected AstLocal table")
		assertError(function()
			return Ouro.Ast.print({
				type = "AstExprGroup",
				expr = 42,
			})
		end, "expected AST node")
	end)

	test("disambiguates type assertions before < and validates options + ParseResult helpers", function()
		local ast1: Ouro.AstTable = {
			type = "AstExprBinary",
			op = "CompareLt",
			left = {
				type = "AstExprTypeAssertion",
				expr = { type = "AstExprGlobal", global = "x" },
				annotation = { type = "AstTypeReference", name = "Foo" },
			},
			right = { type = "AstExprGlobal", global = "y" },
		}
		local printed1 = Ouro.Ast.print(ast1)
		sert.eq(printed1, "(x :: Foo) < y")
		local reparsed1 = Ouro.parseExpression(printed1, { requireEOF = true })
		expect(reparsed1.status == "ok", reparsed1:formatDiagnostics())

		local src2 = "return ((x :: Foo) < Bar) > -1"
		local pr2 = Ouro.parse(src2)
		sert.eq(pr2.status, "ok")
		local printed2 = pr2:print()
		local reparsed2 = Ouro.parse(printed2)
		expect(reparsed2.status == "ok", reparsed2:formatDiagnostics())
		local tbl2 = assert(pr2:toTables())
		sert.eq(tbl2.type, "AstStatBlock")

		assertError(function()
			return Ouro.Ast.print(pr2, setmetatable({}, {}) :: any)
		end, "plain table without a metatable")
		assertError(function()
			return Ouro.Ast.print(pr2, { indent = "abc" })
		end, "spaces or tabs")
		assertError(function()
			return Ouro.Ast.print(pr2, { newline = "x" })
		end, "newline")
		assertError(function()
			return Ouro.Ast.print(pr2, { compcat = true } :: any)
		end, "compact")
	end)
end)

return true
