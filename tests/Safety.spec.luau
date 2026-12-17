--!strict
-- Seeded and property-based malformed-source and bytecode verifier safety checks. Every generated input is checked, never skipped.
local Ast = require("../src/Ast")
local BytecodeBuilder = require("../src/Internal/BytecodeBuilder")
local BytecodeCodec = require("../src/Internal/BytecodeCodec")
local BytecodeDefs = require("../src/Internal/BytecodeDefs")
local Compiler = require("../src/Internal/Compiler")
local Helpers = require("./Helpers")
local Lexer = require("../src/Internal/Lexer")
local Ouro = require("../")
local Parser = require("../src/Internal/Parser")
local T = require("../src/Tokens")
local Types = require("../src/Types")
local VM = require("../src/VM")
local sert = require("@sert") :: any

local describe = sert.describe
local test = sert.test
local prop = sert.prop
local gen = sert.gen
local expect = sert
local Tags = BytecodeDefs.Tags

local vocabulary = {
	"local",
	"const",
	"function",
	"end",
	"if",
	"then",
	"else",
	"elseif",
	"while",
	"do",
	"repeat",
	"until",
	"for",
	"in",
	"return",
	"break",
	"continue",
	"type",
	"export",
	"declare",
	"class",
	"typeof",
	"read",
	"write",
	"x",
	"a",
	"number",
	"string",
	"T",
	"1",
	"0b",
	"0xgg",
	"(",
	")",
	"[",
	"]",
	"{",
	"}",
	",",
	";",
	":",
	"::",
	"=",
	"==",
	"...",
	"->",
	"+",
	"|",
	"&",
	"?",
	"<",
	">",
	"@",
	"@[native]",
	"`a{x}b`",
	"`{{",
	"'broken",
	"'\\256'",
	"--[[",
	"--!strict\n",
	"\0",
	"\xff",
	"\n",
}

local profiles = { "upstream", "studio", "experimental" }
local entrypoints: { { name: string, fn: (string, Parser.ParseOptions?) -> Parser.ParseResult } } = {
	{ name = "chunk", fn = Parser.parse },
	{ name = "expression", fn = Parser.parseExpression },
	{ name = "type", fn = Parser.parseType },
}

local function assertResultInvariants(result: Parser.ParseResult, source: string, verifyTreeWalk: boolean)
	expect(
		result.status == "ok" or result.status == "syntaxError" or result.status == "limit",
		`unexpected status {result.status}`
	)
	sert.eq(result:reconstruct(), source, "lossless reconstruction matches source")
	for _, diagnostic in result.diagnostics do
		expect(
			diagnostic.start >= 0 and diagnostic.finish >= diagnostic.start and diagnostic.finish <= #source,
			`diagnostic span [{diagnostic.start}, {diagnostic.finish}] within [0, {#source}]`
		)
	end
	if result.root ~= 0 then
		local tbl = assert(Ast.toTables(result))
		sert.eq(tbl.type, result:kindName(result.root), "Ast.toTables root type matches kindName")
		if verifyTreeWalk then
			local visited: { [number]: boolean } = {}
			local function walk(id: number)
				if id == 0 then
					return
				end
				expect(not visited[id], `AST node {id} visited once (strictly a tree)`)
				visited[id] = true
				expect(result:kind(id) > 0, `node {id} has positive numeric kind`)
				expect(result:kindName(id) ~= "", `node {id} has non-empty kindName`)
				local a, b = result:range(id)
				expect(a >= 0 and b >= a and b <= #source, `node {id} range [{a}, {b}] within [0, {#source}]`)
				local count = result:childCount(id)
				sert.eq(result:childAt(id, count + 1), 0, "childAt past childCount returns 0")
				for i = 1, count do
					local childId = result:childAt(id, i)
					expect(childId > 0, `child #{i} of node {id} is positive`)
					walk(childId)
				end
			end
			walk(result.root)
		end
	end
end

describe("Safety", function()
	test("3,000 seeded malformed-source fuzz cases terminate and preserve lossless invariants", function()
		local randomState = 742
		local function nextRandom(n: number): number
			randomState = (randomState * 48271) % 2147483647
			return randomState % n + 1
		end
		local samples = 1000
		for _ = 1, samples do
			local count = nextRandom(50)
			local parts = table.create(count)
			for i = 1, count do
				parts[i] = vocabulary[nextRandom(#vocabulary)]
			end
			local source = table.concat(parts, " ")
			local profile = profiles[nextRandom(#profiles)]
			for _, entry in entrypoints do
				local result = entry.fn(
					source,
					{ profile = profile :: any, lossless = true, recursionLimit = 64, errorLimit = 12 }
				)
				assertResultInvariants(result, source, false)
			end
		end
	end)

	prop("shrinkable malformed token soup preserves AST tree and lossless invariants", function(g)
		local parts = g:list(function(step)
			return step:pick(vocabulary)
		end, 1, 35)
		local sep = g:pick({ " ", "\n", "", "\t" })
		local profile = g:pick(profiles)
		local source = table.concat(parts, sep)
		g:note(function()
			return `profile={profile} source={string.format("%q", source)}`
		end)

		for _, entry in entrypoints do
			local result = entry.fn(source, {
				profile = profile :: any,
				allowDeclarationSyntax = profile == "experimental",
				lossless = true,
				recursionLimit = 64,
				errorLimit = 12,
			})
			assertResultInvariants(result, source, true)
		end
	end, { runs = 300 })

	prop("shrinkable raw byte, escape, comment, and interpolation soup never crashes", function(g)
		local fragments = {
			"`a{",
			"}b`",
			"`{{",
			"}}`",
			"[=[",
			"]=]",
			"--[==[",
			"]==]",
			"--!strict\r\n",
			"'\\z \r\n",
			"'\\u{1f600}",
			"'\\u{110000}'",
			"'\\x41\\256'",
			"0x1_000_ffff_ffff_ffffi",
			"0b1010_i",
			"\0",
			"\r",
			"\n",
			"\xff\xc0",
			"local x: (number, ...string) -> (boolean, ...number) = ",
			"declare extern type T extends Base with [string]: number function f(self): nil end",
			"class C extends B public x: number function m(self) return 1 end end",
		}
		local list = g:list(function(step)
			return step:pick(fragments)
		end, 1, 20)
		local source = table.concat(list, "")
		local profile = g:pick(profiles)
		g:note(function()
			return `profile={profile} source={string.format("%q", source)}`
		end)

		for _, entry in entrypoints do
			local result = entry.fn(source, {
				profile = profile :: any,
				allowDeclarationSyntax = profile == "experimental",
				lossless = true,
				recursionLimit = 48,
				errorLimit = 10,
			})
			assertResultInvariants(result, source, true)
		end
	end, { runs = 200 })

	prop(
		"adversarial malformedString, boundaryInt, and boundaryFloat inputs never crash lexer, parser, or compiler",
		function(g: any)
			local malformedParts: { string } = g:draw(gen.list(gen.malformedString(), 1, 6))
			local bInt: number = g:draw(gen.boundaryInt())
			local bFloat: number = g:draw(gen.boundaryFloat())
			local profile: string = g:draw(gen.pick(profiles))
			local numSnippet = `local a = {tostring(bInt)}; local b = {tostring(bFloat)};`
			local rawMalformed = table.concat(malformedParts, "\n")
			for _, source in { rawMalformed, numSnippet .. "\n" .. rawMalformed, `return "{rawMalformed}"` } do
				local lex = Lexer.new(source, { lossless = true, skipComments = false, profile = profile :: any })
				local steps = 0
				while lex:next() ~= T.Eof do
					steps += 1
					expect(steps <= #source + 4, "lexer always progresses toward EOF")
				end

				for _, entry in entrypoints do
					local result = entry.fn(source, {
						profile = profile :: any,
						allowDeclarationSyntax = profile == "experimental",
						lossless = true,
						recursionLimit = 32,
						errorLimit = 8,
					})
					assertResultInvariants(result, source, true)
				end

				local comp = Compiler.compileResult(source, {
					optimizationLevel = 2,
					parse = {
						profile = profile :: any,
						allowDeclarationSyntax = profile == "experimental",
						recursionLimit = 32,
						errorLimit = 8,
					},
				})
				expect(
					comp.status == "ok" or comp.status == "parseError" or comp.status == "compileError",
					`unexpected compileResult status {comp.status}`
				)
				if comp.status ~= "ok" then
					sert.eq(comp.bytecode, nil)
					expect(type(comp.error) == "string" and #comp.error > 0, "structured error message present")
					expect(#comp.diagnostics > 0, "structured diagnostics present")
				end
			end
		end,
		{ runs = 150 }
	)

	prop(
		"bytecode deserializer and VM loader safely reject malformedString and truncated/corrupted bytecode buffers",
		function(g: any)
			local raw: string = g:draw(gen.malformedString())
			local headerByte: number = g:draw(gen.boundaryInt(0, 255))
			local secondByte: number = g:draw(gen.boundaryInt(0, 255))
			-- Direct malformed string into VM.loadBytecode and BytecodeCodec.deserialize
			local fnRaw, errRaw = VM.loadBytecode(raw, { name = "=fuzz", instructionLimit = 500 })
			if fnRaw == nil then
				expect(type(errRaw) == "string", "VM.loadBytecode returns error string on failure")
			else
				local okRun, errRun = pcall(fnRaw)
				if not okRun then
					expect(type(errRun) == "string", "fuzzed raw bytecode runtime error is string")
				end
			end

			-- Construct bounded header-corrupted buffer (keeping varint counts small so invalid headers/tags fail fast)
			local headerCorrupted = string.char(headerByte % 256, secondByte % 256, 1, 2, 65, 66, 1, 0, 0, 0, 0, 0)
			local deserMod, deserErr = BytecodeCodec.deserialize(headerCorrupted)
			if not deserMod then
				expect(
					type(deserErr) == "string" and #(deserErr :: string) > 0,
					"deserialize error is non-empty string"
				)
			end
			local fnHdr, errHdr = VM.loadBytecode(headerCorrupted, { name = "=hdr", instructionLimit = 500 })
			if fnHdr == nil then
				expect(type(errHdr) == "string" and #errHdr > 0, "VM.loadBytecode returns structured error string")
			else
				local okRun, errRun = pcall(fnHdr)
				if not okRun then
					expect(type(errRun) == "string", "fuzzed header bytecode runtime error is string")
				end
			end
		end,
		{ runs = 150 }
	)

	test("bytecode verifier/deserializer rejects every truncated prefix and corrupted constant tag cleanly", function()
		local validBc = assert(Compiler.compile(
			[[
			local function add(a: number, b: number): number
				local s = "hello"
				return a + b + #s
			end
			return add(10, 32)
		]],
			{ optimizationLevel = 2, debugLevel = 2, typeInfoLevel = 1 }
		))
		expect(string.byte(validBc, 1) ~= 0, "valid baseline bytecode")

		-- Empty bytecode
		local modEmpty, errEmpty = BytecodeCodec.deserialize("")
		sert.eq(modEmpty, nil)
		expect(string.find(tostring(errEmpty), "empty bytecode", 1, true) ~= nil, "empty bytecode error")
		local fnEmpty, vmErrEmpty = VM.loadBytecode("")
		sert.eq(fnEmpty, nil)
		sert.eq(vmErrEmpty, "empty bytecode")

		-- Error-status bytecode (first byte 0)
		local errBc = BytecodeCodec.encodeError(":1: syntax error")
		sert.eq(BytecodeCodec.decodeError(errBc), ":1: syntax error")
		local modErrBc, msgErrBc = BytecodeCodec.deserialize(errBc)
		sert.eq(modErrBc, nil)
		sert.eq(msgErrBc, ":1: syntax error")
		local fnErrBc, vmMsgErrBc = VM.loadBytecode(errBc)
		sert.eq(fnErrBc, nil)
		sert.eq(vmMsgErrBc, ":1: syntax error")

		-- Version and typeversion mismatches
		for _, badVer in { 1, 2, 15, 99, 255 } do
			local bad = string.char(badVer, Tags.LBC_TYPE_VERSION_TARGET) .. string.sub(validBc, 3)
			local modV, errV = BytecodeCodec.deserialize(bad)
			sert.eq(modV, nil)
			expect(string.find(tostring(errV), "bytecode version mismatch", 1, true) ~= nil, "version mismatch")
		end
		for _, badTypeVer in { 0, 4, 99, 255 } do
			local bad = string.char(Tags.LBC_VERSION_TARGET, badTypeVer) .. string.sub(validBc, 3)
			local modTV, errTV = BytecodeCodec.deserialize(bad)
			sert.eq(modTV, nil)
			expect(
				string.find(tostring(errTV), "bytecode type version mismatch", 1, true) ~= nil,
				"type version mismatch"
			)
		end

		-- Every truncated prefix from 1 to #validBc - 1 must fail cleanly without hanging
		for cut = 1, #validBc - 1 do
			local prefix = string.sub(validBc, 1, cut)
			local modPrefix, errPrefix = BytecodeCodec.deserialize(prefix)
			sert.eq(modPrefix, nil, `truncated prefix of length {cut}/{#validBc} must fail`)
			expect(type(errPrefix) == "string" and #(errPrefix :: string) > 0, "truncated prefix reports error message")
		end

		-- Invalid constant tag in proto constant table
		local craftedInvalidConst = buffer.fromstring(string.char(
			Tags.LBC_VERSION_MIN, -- version 3 (no typesversion, no protoSize)
			0, -- 0 strings
			1, -- 1 proto
			2, -- maxstacksize
			0, -- numparams
			0, -- nups
			0, -- is_vararg
			0, -- sizecode = 0
			1, -- sizek = 1
			250 -- invalid constant tag 250
		))
		local modConst, errConst = BytecodeCodec.deserialize(craftedInvalidConst)
		sert.eq(modConst, nil)
		expect(string.find(tostring(errConst), "Unexpected constant kind: 250", 1, true) ~= nil, "bad constant kind")

		-- Invalid mainid in ProtoModule
		local mod = table.clone(assert(BytecodeCodec.deserialize(validBc)))
		mod.mainid = 999
		local fnBadMain, errBadMain = VM.loadProto(mod, { name = "=badmain" })
		sert.eq(fnBadMain, nil)
		sert.eq(errBadMain, "invalid main proto id")
	end)

	test(
		"static proto verifier rejects out-of-bounds registers, constants, upvalues, child protos, and jumps",
		function()
			local Opcodes = BytecodeDefs.Opcodes
			local encodeABC = Helpers.encodeABC
			local encodeAD = Helpers.encodeAD
			local encodeE = Helpers.encodeE

			local function makeBaseModule(
				code: { number },
				kTypes: { number }?,
				kValues: { any }?,
				maxstack: number?,
				nups: number?,
				p: { number }?,
				extraProtos: { any }?
			): any
				local protos: { any } = {
					{
						id = 0,
						bytecodeid = 0,
						maxstacksize = maxstack or 2,
						numparams = 0,
						nups = nups or 0,
						isvararg = false,
						flags = 0,
						code = code,
						kTypes = kTypes or {},
						kValues = kValues or {},
						p = p or {},
					},
				}
				if extraProtos then
					for _, ep in extraProtos do
						table.insert(protos, ep)
					end
				end
				return {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = { "x" },
					mainid = 0,
					protos = protos,
				}
			end

			local retInsn = encodeABC(Opcodes.LOP_RETURN, 0, 1, 0)
			local twoUpChild = {
				id = 2,
				bytecodeid = 2,
				maxstacksize = 2,
				numparams = 0,
				nups = 1,
				isvararg = false,
				flags = 0,
				code = { retInsn },
				kTypes = {},
				kValues = {},
				p = {},
			}
			local capOobMid = {
				id = 1,
				bytecodeid = 1,
				maxstacksize = 2,
				numparams = 0,
				nups = 1,
				isvararg = false,
				flags = 0,
				code = {
					encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0),
					encodeABC(Opcodes.LOP_CAPTURE, 2, 1, 0),
					retInsn,
				},
				kTypes = {},
				kValues = {},
				p = { 2 },
			}
			local badCases: { { name: string, mod: any, match: string } } = {
				-- Register out of bounds
				{
					name = "MOVE a OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_MOVE, 2, 0, 0), retInsn }, nil, nil, 2),
					match = "register out of bounds",
				},
				{
					name = "MOVE b OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_MOVE, 0, 5, 0), retInsn }, nil, nil, 2),
					match = "register out of bounds",
				},
				{
					name = "ADD c OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_ADD, 0, 0, 3), retInsn }, nil, nil, 2),
					match = "register out of bounds",
				},
				{
					name = "CONCAT b > c",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_CONCAT, 0, 2, 1), retInsn }, nil, nil, 4),
					match = "register out of bounds",
				},
				{
					name = "CALL args OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_CALL, 1, 3, 1), retInsn }, nil, nil, 2),
					match = "call register out of bounds",
				},
				{
					name = "CALL rets OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_CALL, 1, 1, 3), retInsn }, nil, nil, 2),
					match = "call register out of bounds",
				},
				{
					name = "NAMECALL a+1 OOB",
					mod = makeBaseModule(
						{ encodeABC(Opcodes.LOP_NAMECALL, 1, 0, 0), 0, retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "m" },
						2
					),
					match = "register out of bounds",
				},
				{
					name = "JUMPIFEQ aux reg OOB",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_JUMPIFEQ, 0, 1), 9, retInsn }, nil, nil, 2),
					match = "register out of bounds",
				},
				{
					name = "FORNPREP a+2 OOB",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_FORNPREP, 1, 0), retInsn }, nil, nil, 3),
					match = "for-loop register out of bounds",
				},
				{
					name = "FORGLOOP regs OOB",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_FORGLOOP, 0, 1), 2, retInsn }, nil, nil, 4),
					match = "for-loop register out of bounds",
				},
				-- Constant index and constant kind checks
				{
					name = "LOADK OOB",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_LOADK, 0, 0), retInsn }, {}, {}, 2),
					match = "constant index out of bounds",
				},
				{
					name = "LOADKX OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_LOADKX, 0, 0, 0), 3, retInsn }, {}, {}, 2),
					match = "constant index out of bounds",
				},
				{
					name = "GETTABLEKS k OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_GETTABLEKS, 0, 0, 0), 1, retInsn }, {}, {}, 2),
					match = "constant index out of bounds",
				},
				{
					name = "DUPTABLE non-table k",
					mod = makeBaseModule(
						{ encodeAD(Opcodes.LOP_DUPTABLE, 0, 0), retInsn },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 },
						2
					),
					match = "invalid duptable constant",
				},
				{
					name = "ADDK non-number k",
					mod = makeBaseModule(
						{ encodeABC(Opcodes.LOP_ADDK, 0, 0, 0), retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "x" },
						2
					),
					match = "arithmetic K constant must be number",
				},
				{
					name = "JUMPXEQKN non-number k",
					mod = makeBaseModule(
						{ encodeAD(Opcodes.LOP_JUMPXEQKN, 0, 1), 0, retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "x" },
						2
					),
					match = "JUMPXEQKN constant must be number",
				},
				{
					name = "JUMPXEQKS non-string k",
					mod = makeBaseModule(
						{ encodeAD(Opcodes.LOP_JUMPXEQKS, 0, 1), 0, retInsn },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 },
						2
					),
					match = "JUMPXEQKS constant must be string",
				},
				-- Upvalue and capture checks
				{
					name = "GETUPVAL OOB",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_GETUPVAL, 0, 0, 0), retInsn }, nil, nil, 2, 0),
					match = "upvalue index out of bounds",
				},
				{
					name = "CAPTURE upval OOB",
					mod = makeBaseModule({
						encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0),
						encodeABC(Opcodes.LOP_CAPTURE, 0, 0, 0),
						retInsn,
					}, nil, nil, 2, 0, { 1 }, { capOobMid, twoUpChild }),
					match = "capture upvalue out of bounds",
				},
				{
					name = "CAPTURE reg OOB",
					mod = makeBaseModule(
						{
							encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0),
							encodeABC(Opcodes.LOP_CAPTURE, 1, 4, 0),
							retInsn,
						},
						nil,
						nil,
						2,
						0,
						{ 1 },
						{
							{
								id = 1,
								bytecodeid = 1,
								maxstacksize = 2,
								numparams = 0,
								nups = 1,
								isvararg = false,
								flags = 0,
								code = { retInsn },
								kTypes = {},
								kValues = {},
								p = {},
							},
						}
					),
					match = "capture register out of bounds",
				},
				{
					name = "CAPTURE invalid type",
					mod = makeBaseModule(
						{
							encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0),
							encodeABC(Opcodes.LOP_CAPTURE, 3, 0, 0),
							retInsn,
						},
						nil,
						nil,
						2,
						0,
						{ 1 },
						{
							{
								id = 1,
								bytecodeid = 1,
								maxstacksize = 2,
								numparams = 0,
								nups = 1,
								isvararg = false,
								flags = 0,
								code = { retInsn },
								kTypes = {},
								kValues = {},
								p = {},
							},
						}
					),
					match = "invalid capture type",
				},
				-- Child proto and closure checks
				{
					name = "NEWCLOSURE child OOB",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0), retInsn }, nil, nil, 2, 0, {}),
					match = "child proto index out of bounds",
				},
				{
					name = "NEWCLOSURE missing CAPTURE",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0), retInsn }, nil, nil, 2, 0, { 1 }, {
						{
							id = 1,
							bytecodeid = 1,
							maxstacksize = 2,
							numparams = 0,
							nups = 1,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = {},
							kValues = {},
							p = {},
						},
					}),
					match = "expected LOP_CAPTURE",
				},
				{
					name = "DUPCLOSURE bad k",
					mod = makeBaseModule(
						{ encodeAD(Opcodes.LOP_DUPCLOSURE, 0, 0), retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "nope" },
						2
					),
					match = "invalid closure constant",
				},
				-- Jump target and fastcall checks
				{
					name = "JUMP past end",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_JUMP, 0, 5), retInsn }, nil, nil, 2),
					match = "jump target out of bounds",
				},
				{
					name = "JUMPBACK before start",
					mod = makeBaseModule({ encodeAD(Opcodes.LOP_JUMPBACK, 0, -5), retInsn }, nil, nil, 2),
					match = "jump target out of bounds",
				},
				{
					name = "JUMPX past end",
					mod = makeBaseModule({ encodeE(Opcodes.LOP_JUMPX, 10), retInsn }, nil, nil, 2),
					match = "jump target out of bounds",
				},
				{
					name = "LOADB skip past end",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_LOADB, 0, 1, 5), retInsn }, nil, nil, 2),
					match = "jump target out of bounds",
				},
				{
					name = "LOADB misaligned skip",
					mod = makeBaseModule(
						{ encodeABC(Opcodes.LOP_LOADB, 0, 1, 1), encodeABC(Opcodes.LOP_LOADKX, 0, 0, 0), 0, retInsn },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 },
						2
					),
					match = "misaligned jump target",
				},
				{
					name = "FASTCALL1 target not CALL",
					mod = makeBaseModule({ encodeABC(Opcodes.LOP_FASTCALL1, 1, 0, 0), retInsn }, nil, nil, 2),
					match = "fastcall target is not CALL",
				},
				{
					name = "FASTCALL2 aux reg OOB",
					mod = makeBaseModule(
						{ encodeABC(Opcodes.LOP_FASTCALL2, 14, 0, 1), 9, encodeABC(Opcodes.LOP_CALL, 0, 3, 2), retInsn },
						nil,
						nil,
						4
					),
					match = "fastcall register out of bounds",
				},
				{
					name = "FASTCALL2K aux k OOB",
					mod = makeBaseModule({
						encodeABC(Opcodes.LOP_FASTCALL2K, 14, 0, 1),
						3,
						encodeABC(Opcodes.LOP_CALL, 0, 3, 2),
						retInsn,
					}, {}, {}, 4),
					match = "fastcall constant index out of bounds",
				},
				{
					name = "FASTCALL3 aux reg OOB",
					mod = makeBaseModule({
						encodeABC(Opcodes.LOP_FASTCALL3, 14, 0, 1),
						0x0500,
						encodeABC(Opcodes.LOP_CALL, 0, 4, 2),
						retInsn,
					}, nil, nil, 5),
					match = "fastcall register out of bounds",
				},
				{
					name = "Truncated two-word instruction",
					mod = makeBaseModule(
						{ encodeABC(Opcodes.LOP_LOADKX, 0, 0, 0) },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 },
						2
					),
					match = "truncated two-word instruction",
				},
			}

			for _, c in badCases do
				local fn, err = VM.loadProto(c.mod, { name = "=bad_proto" })
				sert.eq(fn, nil, `verifier must reject {c.name}`)
				expect(string.find(tostring(err), c.match, 1, true) ~= nil, `{c.name}: {err}`)
			end
		end
	)

	test("rejects hostile binary bytecode and malformed ProtoModule payloads cleanly", function()
		local Opcodes = BytecodeDefs.Opcodes
		local Tags = BytecodeDefs.Tags
		local function encodeABC(op: number, a: number, b: number, c: number): number
			return bit32.bor(
				bit32.band(op, 0xff),
				bit32.lshift(bit32.band(a, 0xff), 8),
				bit32.lshift(bit32.band(b, 0xff), 16),
				bit32.lshift(bit32.band(c, 0xff), 24)
			)
		end
		local function encodeAD(op: number, a: number, d: number): number
			local ud = if d < 0 then d + 0x10000 else d
			return bit32.bor(bit32.band(op, 0xff), bit32.lshift(bit32.band(a, 0xff), 8), bit32.lshift(ud, 16))
		end

		-- 1. Binary readVarInt >35 continuation bytes, giant stringCount/protoCount, v12 protoSize=0 rewind
		local hugeVarint = string.char(Tags.LBC_VERSION_TARGET, Tags.LBC_TYPE_VERSION_TARGET)
			.. string.rep("\128", 150)
			.. "\1"
		local modVi, errVi = BytecodeCodec.deserialize(hugeVarint)
		sert.eq(modVi, nil)
		expect(string.find(tostring(errVi), "invalid varint", 1, true) ~= nil, tostring(errVi))
		local fnVi, vmErrVi = VM.loadBytecode(hugeVarint, { name = "=vi" })
		sert.eq(fnVi, nil)
		expect(string.find(tostring(vmErrVi), "invalid varint", 1, true) ~= nil, tostring(vmErrVi))

		local giantStr =
			string.char(Tags.LBC_VERSION_TARGET, Tags.LBC_TYPE_VERSION_TARGET, 0xff, 0xff, 0xff, 0xff, 0x07)
		local fnGS, errGS = VM.loadBytecode(giantStr, { name = "=giant_str" })
		sert.eq(fnGS, nil)
		expect(type(errGS) == "string" and #errGS > 0, tostring(errGS))

		local protoSizeRewind = string.char(
			Tags.LBC_VERSION_TARGET,
			Tags.LBC_TYPE_VERSION_TARGET,
			0, -- 0 strings
			0, -- typesversion 3 userdata sentinel
			1, -- 1 proto
			0, -- protoSize = 0 (must fail invalid proto size)
			2,
			0,
			0,
			0,
			0,
			0,
			1,
			Opcodes.LOP_RETURN,
			0,
			1,
			0,
			0,
			0,
			0,
			0,
			0,
			0
		)
		local modRw, errRw = BytecodeCodec.deserialize(protoSizeRewind)
		sert.eq(modRw, nil)
		expect(string.find(tostring(errRw), "invalid proto size", 1, true) ~= nil, tostring(errRw))

		-- 2. Giant NEWTABLE aux preallocation is capped safely without OOM
		local bigTblMod = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			mainid = 0,
			protos = {
				{
					id = 0,
					maxstacksize = 2,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = {
						encodeABC(Opcodes.LOP_NEWTABLE, 0, 0, 0),
						0x7fffffff,
						encodeABC(Opcodes.LOP_RETURN, 0, 2, 0),
					},
					kTypes = {},
					kValues = {},
					p = {},
					linedefined = 1,
				},
			},
		}
		local bigTblFn = assert(VM.loadProto(bigTblMod :: any, { name = "=big_tbl" }))
		sert.eq(type(bigTblFn()), "table")

		-- 3. Hostile ProtoModule edge cases: mainProto.nups>0, empty code, NaN key, GETIMPORT aux=0, misaligned jumps, non-terminating end, bad id
		local retInsn = encodeABC(Opcodes.LOP_RETURN, 0, 1, 0)
		local validImpId = BytecodeBuilder.getImportId(1)
		local hostileMods: { { name: string, mod: any, match: string } } = {
			{
				name = "mainProto nups > 0",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 1,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = {},
							kValues = {},
							p = {},
						},
					},
				},
				match = "main proto cannot have upvalues",
			},
			{
				name = "empty code",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = {},
							kTypes = {},
							kValues = {},
							p = {},
						},
					},
				},
				match = "empty proto code",
			},
			{
				name = "NaN table key",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { encodeAD(Opcodes.LOP_DUPTABLE, 0, 0), retInsn },
							kTypes = { Tags.LBC_CONSTANT_TABLE, Tags.LBC_CONSTANT_NUMBER },
							kValues = {
								{ keys = { 1 }, length = 1 },
								0 / 0,
							},
							p = {},
						},
					},
				},
				match = "table constant key cannot be NaN",
			},
			{
				name = "GETIMPORT aux=0",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { encodeAD(Opcodes.LOP_GETIMPORT, 0, 0), 0, retInsn },
							kTypes = { Tags.LBC_CONSTANT_IMPORT, Tags.LBC_CONSTANT_STRING },
							kValues = { validImpId, "math" },
							p = {},
						},
					},
				},
				match = "import aux constant index out of bounds",
			},
			{
				name = "misaligned jump into AUX word",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = {
								encodeABC(Opcodes.LOP_GETGLOBAL, 0, 0, 0),
								0, -- aux word at pc=2
								encodeAD(Opcodes.LOP_JUMP, 0, -2), -- target pc = 3 + 1 - 2 = 2
								retInsn,
							},
							kTypes = { Tags.LBC_CONSTANT_STRING },
							kValues = { "print" },
							p = {},
						},
					},
				},
				match = "misaligned jump target",
			},
			{
				name = "misaligned jump into CAPTURE slot",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = {
								encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0),
								encodeABC(Opcodes.LOP_CAPTURE, 0, 1, 0), -- capture slot at pc=2
								encodeAD(Opcodes.LOP_JUMP, 0, -2), -- target pc = 3 + 1 - 2 = 2
								retInsn,
							},
							kTypes = {},
							kValues = {},
							p = { 1 },
						},
						{
							id = 1,
							maxstacksize = 2,
							numparams = 0,
							nups = 1,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = {},
							kValues = {},
							p = {},
						},
					},
				},
				match = "misaligned jump target",
			},
			{
				name = "non-terminating final instruction",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { encodeABC(Opcodes.LOP_NOP, 0, 0, 0) },
							kTypes = {},
							kValues = {},
							p = {},
						},
					},
				},
				match = "proto does not terminate cleanly",
			},
			{
				name = "bad proto.id",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 5,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = {},
							kValues = {},
							p = {},
						},
					},
				},
				match = "malformed proto header",
			},
			{
				name = "import constant non-string piece",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = { Tags.LBC_CONSTANT_IMPORT, Tags.LBC_CONSTANT_NUMBER },
							kValues = { validImpId, 1 },
							p = {},
						},
					},
				},
				match = "import constant piece must be string",
			},
			{
				name = "invalid vector constant",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = { Tags.LBC_CONSTANT_VECTOR },
							kValues = { { 1, "bad", 3 } },
							p = {},
						},
					},
				},
				match = "invalid vector constant",
			},
			{
				name = "invalid string constant value",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = { Tags.LBC_CONSTANT_STRING },
							kValues = { 0 / 0 },
							p = {},
						},
					},
				},
				match = "invalid string constant",
			},
			{
				name = "bad aux non-integer NEWTABLE",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { encodeABC(Opcodes.LOP_NEWTABLE, 0, 0, 0), "bad", retInsn },
							kTypes = {},
							kValues = {},
							p = {},
						},
					},
				},
				match = "invalid instruction aux word",
			},
			{
				name = "bad aux float JUMPIFEQ",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { encodeAD(Opcodes.LOP_JUMPIFEQ, 0, 1), 0.5, retInsn },
							kTypes = {},
							kValues = {},
							p = {},
						},
					},
				},
				match = "invalid instruction aux word",
			},
			{
				name = "stateful frozen metatable on constant table",
				mod = {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 2,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { retInsn },
							kTypes = { Tags.LBC_CONSTANT_TABLE },
							kValues = {
								setmetatable(
									{},
									table.freeze({
										__index = function()
											return "string"
										end,
									})
								),
							},
							p = {},
						},
					},
				},
				match = "invalid table constant",
			},
		}

		for _, hCase in hostileMods do
			local hFn, hErr = VM.loadProto(hCase.mod, { name = "=hostile" })
			sert.eq(hFn, nil, `must reject {hCase.name}`)
			expect(string.find(tostring(hErr), hCase.match, 1, true) ~= nil, `{hCase.name}: {hErr}`)
		end
	end)

	test(
		"enforces coroutine escape, locked/frozen metatables, safeEnv absent-builtin blocking, and vmDebug allowlist",
		function()
			-- 1. coroutine.create(getfenv/setfenv/debug.*) escape attempts and direct host call
			local escapeFn = assert(Ouro.load(
				[[
				local coGet = coroutine.create(getfenv)
				local okG, errG = coroutine.resume(coGet, 0)
				local coSet = coroutine.create(setfenv)
				local okS, errS = coroutine.resume(coSet, 1, {})
				local coInfo0 = coroutine.create(debug.info)
				local okI0, errI0 = coroutine.resume(coInfo0, 0, "s")
				local coInfo1 = coroutine.create(debug.info)
				local okI1, errI1 = coroutine.resume(coInfo1, 1, "s")
				local coTb = coroutine.create(debug.traceback)
				local okT, errT = coroutine.resume(coTb, "probe")
				local dbgKeys = {}
				for k in debug do
					dbgKeys[k] = true
				end
				return okG, errG, okS, errS, okI0, errI0, okI1, errI1, okT, errT, dbgKeys,
					debug.sethook == nil, debug.getupvalue == nil, debug.getregistry == nil, getmetatable(_G)
			]],
				{ name = "=escape_checks" }
			))
			local okG, errG, okS, errS, okI0, errI0, okI1, errI1, okT, errT, dbgKeys, noHook, noUpv, noReg, guestMt =
				escapeFn()
			sert.eq(okG, false)
			expect(type(errG) == "string", tostring(errG))
			sert.eq(okS, false)
			expect(type(errS) == "string", tostring(errS))
			sert.eq(okI0, true)
			sert.eq(errI0, "[C]")
			sert.eq(okI1, true)
			sert.eq(errI1, nil)
			sert.eq(okT, true)
			expect(string.find(tostring(errT), "Dispatch", 1, true) == nil, tostring(errT))
			expect(string.find(tostring(errT), "Safety.spec", 1, true) == nil, tostring(errT))
			sert.eq(dbgKeys.traceback, true)
			sert.eq(dbgKeys.info, true)
			local keyCount = 0
			for _ in dbgKeys do
				keyCount += 1
			end
			sert.eq(keyCount, 2)
			sert.eq(noHook, true)
			sert.eq(noUpv, true)
			sert.eq(noReg, true)
			sert.eq(guestMt, "locked")

			-- Calling env.getfenv from host outside VM execution must also refuse
			local isoEnv = VM.createEnvironment()
			local okHostCall = pcall(isoEnv.getfenv, 0)
			sert.eq(okHostCall, false)

			-- 2. Locked metatables on writable envs/sandboxes; frozen table + metatable on readOnly = true
			local writableEnvs: { { [any]: any } } = {
				VM.createEnvironment(),
				VM.createEnvironment({ inheritHost = true }),
				VM.createEnvironment({ libraries = { "base", "math" } }),
				VM.createEnvironment({ libraries = { "base", "math" }, inheritHost = true }),
				VM.forkEnvironment(),
				VM.forkEnvironment(VM.createEnvironment({ globals = { x = 1 }, readOnly = true })),
			}
			for _, wEnv in writableEnvs do
				sert.eq(getmetatable(wEnv :: any), "locked")
				local gMtFn = assert(Ouro.load("return getmetatable(_G)", { name = "=mt_lock", env = wEnv }))
				sert.eq(gMtFn(), "locked")
			end

			local pureReadOnlyEnvs: { { env: { [any]: any }, expectedSeed: number } } = {
				{ env = VM.createEnvironment({ globals = { seed = 1 }, readOnly = true }), expectedSeed = 1 },
				{
					env = VM.createEnvironment({
						globals = { seed = 3 },
						libraries = { "base", "math" },
						readOnly = true,
					}),
					expectedSeed = 3,
				},
			}
			for _, case in pureReadOnlyEnvs do
				local roEnv = case.env
				sert.eq(table.isfrozen(roEnv), true)
				sert.eq(getmetatable(roEnv :: any), nil)
				local okWrite, errWrite = pcall(function()
					roEnv.tamper = 1
				end)
				sert.eq(okWrite, false)
				expect(string.find(string.lower(tostring(errWrite)), "readonly", 1, true) ~= nil, tostring(errWrite))
				local okReMt = pcall(setmetatable :: any, roEnv, {})
				sert.eq(okReMt, false)
				local sbOverRo = VM.forkEnvironment(roEnv, { extra = 99 })
				local roFn = assert(Ouro.load("return seed, extra", { name = "=sb_ro", env = sbOverRo }))
				local sVal, eVal = roFn()
				sert.eq(sVal, case.expectedSeed)
				sert.eq(eVal, 99)
			end

			local inheritReadOnlyEnvs: { { env: { [any]: any }, expectedSeed: number } } = {
				{
					env = VM.createEnvironment({ globals = { seed = 2 }, inheritHost = true, readOnly = true }),
					expectedSeed = 2,
				},
				{
					env = VM.createEnvironment({
						globals = { seed = 4 },
						libraries = { "base", "math" },
						inheritHost = true,
						readOnly = true,
					}),
					expectedSeed = 4,
				},
			}
			for _, case in inheritReadOnlyEnvs do
				local roEnv = case.env
				sert.eq(getmetatable(roEnv :: any), "locked")
				sert.eq(roEnv.math.abs, math.abs)
				expect(roEnv.math.random ~= math.random, "isolated math.random")
				sert.eq(table.isfrozen(roEnv.math), true)
				local okWrite, errWrite = pcall(function()
					roEnv.tamper = 1
				end)
				sert.eq(okWrite, false)
				expect(string.find(string.lower(tostring(errWrite)), "readonly", 1, true) ~= nil, tostring(errWrite))
				local okReMt = pcall(setmetatable :: any, roEnv, {})
				sert.eq(okReMt, false)
				local roGuestFn =
					assert(Ouro.load("return seed, type(math.abs)", { name = "=ro_inherit", env = roEnv }))
				local gSeed, gMathTy = roGuestFn()
				sert.eq(gSeed, case.expectedSeed)
				sert.eq(gMathTy, "function")
				local sbInheritRo = VM.forkEnvironment(roEnv, { extra = 77 })
				local sbGuestFn =
					assert(Ouro.load("return seed, extra", { name = "=sb_ro_inherit", env = sbInheritRo }))
				local sbSeed, sbExtra = sbGuestFn()
				sert.eq(sbSeed, case.expectedSeed)
				sert.eq(sbExtra, 77)
			end

			-- Guest `_G = nil` clearing must not leak host or parent `_G`, while preserving parent immutability,
			-- blocking `rawget(_G, "getfenv")` escapes, and suppressing `loadstring` under `inheritHost = true`
			local gNilInheritEnv = VM.createEnvironment({ globals = { tag = 7 }, inheritHost = true })
			local gNilInheritFn = assert(Ouro.load(
				[[
				local beforeG = _G
				_G = nil
				return beforeG ~= nil, beforeG.tag, _G
			]],
				{ name = "=gnil_inherit", env = gNilInheritEnv }
			))
			local sawBeforeG, beforeTag, afterClearG = gNilInheritFn()
			sert.eq(sawBeforeG, true)
			sert.eq(beforeTag, 7)
			sert.eq(afterClearG, nil)
			sert.eq(gNilInheritEnv._G, nil)
			sert.eq(gNilInheritEnv.tag, 7)

			local parentBase =
				VM.createEnvironment({ globals = { marker = "parent", nested = { v = 1 } }, readOnly = true })
			local gNilSandbox = VM.forkEnvironment(parentBase, { child = "ok" })
			local sbFn = assert(Ouro.load(
				[[
				local beforeG = _G
				local okRaw, errRaw = pcall(rawget(beforeG, "getfenv"), 2)
				_G = nil
				local sawG = _G == nil
				return sawG, okRaw, tostring(errRaw), marker, child
			]],
				{ name = "=sb_gnil", env = gNilSandbox }
			))
			local sawG, okRaw, _errRaw, pMarker, cTag = sbFn()
			sert.eq(sawG, true)
			sert.eq(okRaw, false)
			sert.eq(pMarker, "parent")
			sert.eq(cTag, "ok")
			sert.eq(gNilSandbox._G, nil)
			sert.eq(parentBase.marker, "parent")
			sert.eq(parentBase._G, parentBase)

			local inheritHostEnv = VM.createEnvironment({ inheritHost = true })
			local bypassFn = assert(Ouro.load(
				[[
				local rawGetfenv = rawget(_G, "getfenv")
				local okLvl2, lvl2Env = pcall(_G.getfenv, 2)
				local okBypass = pcall(_G.getfenv, 3)
				local pairHasLoadstring = false
				for k, v in pairs(_G) do
					if k == "loadstring" and v ~= nil then
						pairHasLoadstring = true
					end
				end
				return okLvl2, lvl2Env == _G, okBypass, rawGetfenv == nil, _G.loadstring == nil, pairHasLoadstring
			]],
				{ name = "=host_bypass", env = inheritHostEnv }
			))
			local okLvl2, lvl2Same, okBypass, rawGfNil, noLoadstring, pairLoadstring = bypassFn()
			sert.eq(okLvl2, true)
			sert.eq(lvl2Same, true)
			sert.eq(okBypass, false)
			sert.eq(rawGfNil, true)
			sert.eq(noLoadstring, true)
			sert.eq(pairLoadstring, false)
			local directBypassFn =
				assert(Ouro.load("return _G.getfenv(2)", { name = "=host_bypass_direct", env = inheritHostEnv }))
			sert.eq(pcall(directBypassFn), false)

			local wrappedOverrideEnv = VM.createEnvironment({ globals = { hostGetfenv = getfenv, hostDebug = debug } })
			local wrappedBypassFn = assert(Ouro.load(
				[[
				local rawGf = rawget(_G, "hostGetfenv")
				local okRawLvl2, rawLvl2Env = pcall(rawGf, 2)
				local okRawGf = pcall(rawGf, 3)
				local rawDbg = rawget(_G, "hostDebug")
				return okRawLvl2, rawLvl2Env == _G, okRawGf, rawDbg.getupvalue == nil, rawDbg.getregistry == nil, type(rawDbg.info)
			]],
				{ name = "=host_wrapper_rawget", env = wrappedOverrideEnv }
			))
			local okRawLvl2, rawLvl2Same, okRawGf, noDbgUpv, noDbgReg, dbgInfoTy = wrappedBypassFn()
			sert.eq(okRawLvl2, true)
			sert.eq(rawLvl2Same, true)
			sert.eq(okRawGf, false)
			sert.eq(noDbgUpv, true)
			sert.eq(noDbgReg, true)
			sert.eq(dbgInfoTy, "function")

			-- 3. safeEnv = true + getGlobal never leaks absent or blocked builtins
			local blockedGets: { string } = {}
			local baseOnlyEnv = VM.createEnvironment({ libraries = { "base" } })
			local blockedFn = assert(Ouro.load("return math.abs(-1)", {
				name = "=blocked_safeenv",
				env = baseOnlyEnv,
				safeEnv = true,
				getGlobal = function(name: string, _env: { [any]: any }): any
					table.insert(blockedGets, name)
					return nil
				end,
			}))
			local okBlocked = pcall(blockedFn)
			sert.eq(okBlocked, false)
			sert.eq(table.find(blockedGets, "math") ~= nil, true)
		end
	)

	test(
		"enforces Ouro.load mode rules, verifier constant/header checks, template freezing, and buffer copy",
		function()
			local Ouro = require("../")
			local Opcodes = BytecodeDefs.Opcodes
			local encodeABC = Helpers.encodeABC
			local encodeAD = Helpers.encodeAD

			-- 1. Ouro.load mode defaults ("text" vs "binary" vs "auto")
			local validBc = assert(Ouro.compile("return 40 + 2", { optimizationLevel = 2 }))
			local textFailFn, textFailErr = Ouro.load(validBc)
			sert.eq(textFailFn, nil)
			expect(type(textFailErr) == "string" and #textFailErr > 0, "default mode rejects bytecode string")
			local binFn = assert(Ouro.load(validBc, { name = "=bin_mode", mode = "binary" }))
			sert.eq(binFn(), 42)
			local autoFn = assert(Ouro.load(validBc, { name = "=auto_mode", mode = "auto" }))
			sert.eq(autoFn(), 42)
			local badBinFn, badBinErr = Ouro.load("return 42", { mode = "binary" })
			sert.eq(badBinFn, nil)
			expect(type(badBinErr) == "string" and #badBinErr > 0, "binary mode rejects source text")

			-- 2. DUPTABLE freezes ProtoModule template tables and never shares runtime table mutations across calls
			local tplBc = assert(Ouro.compile("local t = { k = 10 }; t.k += 5; return t.k", { optimizationLevel = 2 }))
			local tplMod = assert(Ouro.Bytecode.deserialize(tplBc))
			local tplFn = assert(Ouro.load(tplMod, { name = "=tpl_iso" }))
			sert.eq(tplFn(), 15)
			sert.eq(tplFn(), 15)

			-- 3. Targeted verifier rejections: LOADK table constant, DUPCLOSURE+LCT_REF, nups=-1, NaN headers,
			--    non-string GETGLOBAL, LOP_NATIVECALL, standalone LOP_CAPTURE
			local retInsn = encodeABC(Opcodes.LOP_RETURN, 0, 1, 0)
			local targetedBad: { { name: string, mod: any, match: string } } = {
				{
					name = "LOADK table template",
					mod = {
						version = Tags.LBC_VERSION_TARGET,
						typesversion = Tags.LBC_TYPE_VERSION_TARGET,
						strings = { "x" },
						mainid = 0,
						protos = {
							{
								id = 0,
								maxstacksize = 2,
								numparams = 0,
								nups = 0,
								isvararg = false,
								flags = 0,
								code = { encodeAD(Opcodes.LOP_LOADK, 0, 1), retInsn },
								kTypes = { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_TABLE },
								kValues = { "x", { keys = { 0 }, length = 1 } },
								p = {},
							},
						},
					},
					match = "invalid constant type for LOADK",
				},
				{
					name = "DUPCLOSURE with LCT_REF",
					mod = {
						version = Tags.LBC_VERSION_TARGET,
						typesversion = Tags.LBC_TYPE_VERSION_TARGET,
						strings = {},
						mainid = 0,
						protos = {
							{
								id = 0,
								maxstacksize = 2,
								numparams = 0,
								nups = 0,
								isvararg = false,
								flags = 0,
								code = {
									encodeAD(Opcodes.LOP_DUPCLOSURE, 0, 0),
									encodeABC(Opcodes.LOP_CAPTURE, BytecodeDefs.Captures.LCT_REF, 1, 0),
									retInsn,
								},
								kTypes = { Tags.LBC_CONSTANT_CLOSURE },
								kValues = { 1 },
								p = {},
							},
							{
								id = 1,
								maxstacksize = 2,
								numparams = 0,
								nups = 1,
								isvararg = false,
								flags = 0,
								code = { retInsn },
								kTypes = {},
								kValues = {},
								p = {},
							},
						},
					},
					match = "DUPCLOSURE cannot capture by reference",
				},
				{
					name = "negative nups",
					mod = {
						version = Tags.LBC_VERSION_TARGET,
						typesversion = Tags.LBC_TYPE_VERSION_TARGET,
						strings = {},
						mainid = 0,
						protos = {
							{
								id = 0,
								maxstacksize = 2,
								numparams = 0,
								nups = -1,
								isvararg = false,
								flags = 0,
								code = { retInsn },
								kTypes = {},
								kValues = {},
								p = {},
							},
						},
					},
					match = "malformed proto header",
				},
				{
					name = "NaN maxstacksize header",
					mod = {
						version = Tags.LBC_VERSION_TARGET,
						typesversion = Tags.LBC_TYPE_VERSION_TARGET,
						strings = {},
						mainid = 0,
						protos = {
							{
								id = 0,
								maxstacksize = 0 / 0,
								numparams = 0,
								nups = 0,
								isvararg = false,
								flags = 0,
								code = { retInsn },
								kTypes = {},
								kValues = {},
								p = {},
							},
						},
					},
					match = "malformed proto header",
				},
				{
					name = "non-string GETGLOBAL constant",
					mod = {
						version = Tags.LBC_VERSION_TARGET,
						typesversion = Tags.LBC_TYPE_VERSION_TARGET,
						strings = {},
						mainid = 0,
						protos = {
							{
								id = 0,
								maxstacksize = 2,
								numparams = 0,
								nups = 0,
								isvararg = false,
								flags = 0,
								code = { encodeABC(Opcodes.LOP_GETGLOBAL, 0, 0, 0), 0, retInsn },
								kTypes = { Tags.LBC_CONSTANT_NUMBER },
								kValues = { 123 },
								p = {},
							},
						},
					},
					match = "global name constant must be string",
				},
				{
					name = "LOP_NATIVECALL rejected",
					mod = {
						version = Tags.LBC_VERSION_TARGET,
						typesversion = Tags.LBC_TYPE_VERSION_TARGET,
						strings = {},
						mainid = 0,
						protos = {
							{
								id = 0,
								maxstacksize = 2,
								numparams = 0,
								nups = 0,
								isvararg = false,
								flags = 0,
								code = { encodeABC(Opcodes.LOP_NATIVECALL, 0, 0, 0), retInsn },
								kTypes = {},
								kValues = {},
								p = {},
							},
						},
					},
					match = "unsupported opcode",
				},
				{
					name = "standalone LOP_CAPTURE rejected",
					mod = {
						version = Tags.LBC_VERSION_TARGET,
						typesversion = Tags.LBC_TYPE_VERSION_TARGET,
						strings = {},
						mainid = 0,
						protos = {
							{
								id = 0,
								maxstacksize = 2,
								numparams = 0,
								nups = 0,
								isvararg = false,
								flags = 0,
								code = { encodeABC(Opcodes.LOP_CAPTURE, BytecodeDefs.Captures.LCT_VAL, 0, 0), retInsn },
								kTypes = {},
								kValues = {},
								p = {},
							},
						},
					},
					match = "unexpected standalone LOP_CAPTURE",
				},
			}
			for _, tc in targetedBad do
				local fBad, eBad = VM.loadProto(tc.mod, { name = "=targeted" })
				sert.eq(fBad, nil, `must reject {tc.name}`)
				expect(string.find(tostring(eBad), tc.match, 1, true) ~= nil, `{tc.name}: {eBad}`)
			end

			-- TOCTOU: mutating child proto after VM.loadProto does not corrupt loaded closure,
			-- and re-loading detects the newly injected malicious opcode
			local mutChildBc =
				assert(Ouro.compile("local function child() return 42 end return child()", { optimizationLevel = 2 }))
			local srcMod = assert(Ouro.Bytecode.deserialize(mutChildBc))
			local clonedProtos: { any } = table.create(#srcMod.protos)
			for i, p in srcMod.protos do
				local cp = table.clone(p)
				cp.code = table.clone(p.code)
				cp.kTypes = table.clone(p.kTypes)
				cp.kValues = table.clone(p.kValues)
				cp.p = table.clone(p.p)
				clonedProtos[i] = cp
			end
			local mutMod = {
				version = srcMod.version,
				typesversion = srcMod.typesversion,
				strings = srcMod.strings,
				protos = clonedProtos,
				mainid = srcMod.mainid,
			}
			local fnToctou1 = assert(VM.loadProto(mutMod :: any, { name = "=toctou" }))
			sert.eq(fnToctou1(), 42)
			clonedProtos[1].code[1] = encodeABC(Opcodes.LOP_NATIVECALL, 0, 0, 0)
			sert.eq(fnToctou1(), 42)
			local fnToctou2, errToctou2 = VM.loadProto(mutMod :: any, { name = "=toctou2" })
			sert.eq(fnToctou2, nil)
			expect(string.find(tostring(errToctou2), "unsupported opcode", 1, true) ~= nil, tostring(errToctou2))

			-- 4. Partially frozen ProtoModule (outer table frozen, inner kValues mutable) is NOT cached across mutations
			local numBc = assert(Ouro.compile("return 123.5", { optimizationLevel = 2 }))
			local frozenSrcMod = assert(Ouro.Bytecode.deserialize(numBc))
			local partialProto = table.clone(frozenSrcMod.protos[1])
			partialProto.kTypes = table.clone(partialProto.kTypes)
			partialProto.kValues = table.clone(partialProto.kValues)
			local partialMod = table.freeze({
				version = frozenSrcMod.version,
				typesversion = frozenSrcMod.typesversion,
				strings = frozenSrcMod.strings,
				protos = { partialProto },
				mainid = 0,
			})
			local pFn1 = assert(VM.loadProto(partialMod :: any, { name = "=partial" }))
			sert.eq(pFn1(), 123.5)
			partialProto.kValues[1] = 456.5
			local pFn2 = assert(VM.loadProto(partialMod :: any, { name = "=partial" }))
			sert.eq(pFn2(), 456.5)

			-- 5. Caller buffer mutation after VM.loadBytecode(buf) must not corrupt execution or lazy line info
			local lineBc = assert(Ouro.compile("local a = 1\nlocal b = 2\nlocal c = 3\nerror('buf_boom')", {
				optimizationLevel = 2,
				debugLevel = 1,
			}))
			local callerBuf = buffer.fromstring(lineBc)
			local bufFn = assert(VM.loadBytecode(callerBuf, { name = "=buf_copy" }))
			buffer.fill(callerBuf, 0, 0xff)
			local okBufRun, errBufRun = pcall(bufFn)
			sert.eq(okBufRun, false)
			expect(string.find(tostring(errBufRun), "buf_copy:4: buf_boom", 1, true) ~= nil, tostring(errBufRun))
		end
	)

	prop("fuzzes mutated valid binary bytecode without unhandled crashes or hangs", function(g: any)
		local baseline = assert(Compiler.compile(
			[[
				local s = 0
				for i = 1, 3 do
					s += i
				end
				return s
			]],
			{ optimizationLevel = 2, debugLevel = 2, typeInfoLevel = 1 }
		))
		local len = #baseline
		local buf = buffer.fromstring(baseline)
		local flips: number = g:int(1, 5)
		for _ = 1, flips do
			local idx: number = g:int(0, len - 1)
			local val: number = g:int(0, 255)
			buffer.writeu8(buf, idx, val)
		end
		local mutated = buffer.tostring(buf)
		local modOrNil, deserErr = BytecodeCodec.deserialize(mutated)
		if modOrNil == nil then
			expect(type(deserErr) == "string" and #(deserErr :: string) > 0, "deserialize error string")
		else
			sert.eq(table.isfrozen(modOrNil :: any), true)
		end
		local fn, err = VM.loadBytecode(mutated, { name = "=mut_fuzz", instructionLimit = 500 })
		if fn == nil then
			expect(type(err) == "string" and #err > 0, "loadBytecode error string")
		else
			local okRun, errRun = pcall(fn)
			if not okRun then
				expect(type(errRun) == "string", "fuzzed mutated bytecode runtime error is string")
			end
		end
	end, { runs = 100 })

	test(
		"enforces instructionLimit on cold opcodes, interrupt on backward FORNPREP, xpcall callLimit, and timeout + resetBudget",
		function()
			local Opcodes = BytecodeDefs.Opcodes

			-- 1. Cold opcodes (NOP/BREAK/CLOSEUPVALS) charge instructionLimit
			local bcbCold = BytecodeBuilder.new()
			local fCold = bcbCold:beginFunction(0, false)
			local loopStart = bcbCold:emitLabel()
			bcbCold:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
			bcbCold:emitABC(Opcodes.LOP_BREAK, 0, 0, 0)
			bcbCold:emitABC(Opcodes.LOP_CLOSEUPVALS, 0, 0, 0)
			local jumpLbl = bcbCold:emitLabel()
			bcbCold:emitAD(Opcodes.LOP_JUMPBACK, 0, 0)
			assert(bcbCold:patchJumpD(jumpLbl, loopStart))
			bcbCold:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
			bcbCold:endFunction(2, 0, 0)
			bcbCold:setMainFunction(fCold)
			bcbCold:finalize()

			local coldFn =
				assert(VM.loadBytecode(bcbCold:getBytecode(), { name = "=cold_limit", instructionLimit = 25 }))
			local okCold, errCold = pcall(coldFn)
			sert.eq(okCold, false)
			expect(string.find(tostring(errCold), "instruction limit exceeded", 1, true) ~= nil, tostring(errCold))

			-- 2. Backward FORNPREP loop triggers interrupt
			local bcbBackFor = BytecodeBuilder.new()
			local fBackFor = bcbBackFor:beginFunction(0, false)
			bcbBackFor:emitAD(Opcodes.LOP_LOADN, 0, 0) -- limit = 0 (idx=1 > limit skips/branches backward to bodyStart)
			bcbBackFor:emitAD(Opcodes.LOP_LOADN, 1, 1) -- step = 1
			bcbBackFor:emitAD(Opcodes.LOP_LOADN, 2, 1) -- idx = 1
			local bodyStart = bcbBackFor:emitLabel()
			bcbBackFor:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
			local prepLbl = bcbBackFor:emitLabel()
			bcbBackFor:emitAD(Opcodes.LOP_FORNPREP, 0, 0)
			assert(bcbBackFor:patchJumpD(prepLbl, bodyStart))
			bcbBackFor:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
			bcbBackFor:endFunction(4, 0, 0)
			bcbBackFor:setMainFunction(fBackFor)
			bcbBackFor:finalize()

			local backTicks = 0
			local backForFn = assert(VM.loadBytecode(bcbBackFor:getBytecode(), {
				name = "=back_forn",
				interruptInterval = 8,
				interrupt = function(): boolean?
					backTicks += 1
					if backTicks >= 3 then
						return false
					end
					return true
				end,
			}))
			local okBackFor, errBackFor = pcall(backForFn)
			sert.eq(okBackFor, false)
			sert.eq(backTicks, 3)
			expect(string.find(tostring(errBackFor), "execution interrupted", 1, true) ~= nil, tostring(errBackFor))

			-- 3. Recursive xpcall under callLimit aborts cleanly
			local recXpFn = assert(Ouro.load(
				[[
				local function dive()
					local ok, res = xpcall(function()
						return dive()
					end, function(err)
						local okH, errH = pcall(dive)
						return if okH then errH else err
					end)
					if not ok then
						error(tostring(res), 0)
					end
					return res
				end
				return dive()
			]],
				{ name = "=rec_xpcall", callLimit = 8 }
			))
			local okRecXp, errRecXp = pcall(recXpFn)
			sert.eq(okRecXp, false)
			expect(string.find(tostring(errRecXp), "call stack overflow", 1, true) ~= nil, tostring(errRecXp))
			local afterFn = assert(Ouro.load("return 9", { name = "=after_xp" }))
			sert.eq(afterFn(), 9)

			-- 4. timeout + VM.resetBudget
			local timeoutFn = assert(Ouro.load("while true do end", { name = "=timeout_loop", timeout = 0.005 }))
			local okTo, errTo = pcall(timeoutFn)
			sert.eq(okTo, false)
			expect(string.find(tostring(errTo), "timeout", 1, true) ~= nil, tostring(errTo))

			local budgetedFn = assert(
				Ouro.load(
					"local s = 0; for i = 1, 60 do s += i end; return s",
					{ name = "=reset_budget", instructionLimit = 220, timeout = 5 }
				)
			)
			sert.eq(budgetedFn(), 1830)
			local okSecond = pcall(budgetedFn)
			sert.eq(okSecond, false)
			sert.eq(VM.resetBudget(budgetedFn), true)
			sert.eq(VM.resetBudget(print), false)
			sert.eq(budgetedFn(), 1830)
		end
	)

	test("Verifier.verify validates binary strings, buffers, custom decoders, and ProtoModules", function()
		local Verifier = require("../src/VM/Internal/Verifier")
		local validSrc = "local x = { a = 1, b = 2 }; return x.a + x.b"
		local validBc = assert(Compiler.compile(validSrc, { optimizationLevel = 2 }))
		local validMod = assert(BytecodeCodec.deserialize(validBc))

		local okStr, errStr = Verifier.verify(validBc)
		sert.eq(okStr, true)
		sert.eq(errStr, nil)

		local okBuf, errBuf = Verifier.verify(buffer.fromstring(validBc))
		sert.eq(okBuf, true)
		sert.eq(errBuf, nil)

		local okMod, errMod = Verifier.verify(validMod)
		sert.eq(okMod, true)
		sert.eq(errMod, nil)

		local xorBc = assert(Compiler.compile(validSrc, {
			optimizationLevel = 2,
			encoder = function(b)
				return bit32.bxor(b, 0x5a)
			end,
		}))
		local okDecFail = Verifier.verify(xorBc)
		sert.eq(okDecFail, false)
		local okDecPass, errDecPass = Verifier.verify(xorBc, function(b)
			return bit32.bxor(b, 0x5a)
		end)
		sert.eq(okDecPass, true)
		sert.eq(errDecPass, nil)

		local badInputs: { any } = {
			"",
			buffer.create(0),
			BytecodeCodec.encodeError(":1: parse error"),
			string.sub(validBc, 1, #validBc - 3),
			{
				version = Tags.LBC_VERSION_TARGET,
				typesversion = Tags.LBC_TYPE_VERSION_TARGET,
				strings = {},
				mainid = 0,
				protos = {
					{
						id = 0,
						maxstacksize = 2,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						code = { Helpers.encodeABC(BytecodeDefs.Opcodes.LOP_NATIVECALL, 0, 0, 0) },
						kTypes = {},
						kValues = {},
						p = {},
					},
				},
			},
		}
		for _, bad in badInputs do
			local okBad, errBad = Verifier.verify(bad)
			sert.eq(okBad, false)
			expect(type(errBad) == "string" and #(errBad :: string) > 0, "expected error message")
		end
		sert.throws(function()
			Verifier.verify(123 :: any)
		end, "string, buffer, or ProtoModule expected")
	end)

	test("enforces opt-in ResourceLimits on createEnvironment, sandbox, LoadOptions, and cloneFunction", function()
		local Ouro = require("../")

		-- Default env (no resourceLimits) preserves frozen stdlib references
		local plainEnv = VM.createEnvironment()
		sert.eq(plainEnv.string, string)
		sert.eq(plainEnv.buffer, buffer)

		-- Invalid resourceLimits validation
		local okBadEnv = pcall(function()
			VM.createEnvironment({ resourceLimits = { maxStringLength = -1 } })
		end)
		sert.eq(okBadEnv, false)
		sert.throws(function()
			Ouro.load("return 1", {
				name = "=bad_rl",
				resourceLimits = { maxBufferSize = 0 / 0 },
			})
		end, "invalid maxBufferSize")

		local limits: Types.ResourceLimits = {
			maxStringLength = 10,
			maxTableSize = 8,
			maxBufferSize = 12,
			maxPatternLength = 5,
		}

		local function checkAllGuards(runCode: (string) -> (boolean, any))
			-- maxStringLength
			local okRep, resRep = runCode("return string.rep('ab', 5)")
			sert.eq(okRep, true)
			sert.eq(resRep, "ababababab")
			local okRepFail, errRep = runCode("return string.rep('ab', 6)")
			sert.eq(okRepFail, false)
			expect(string.find(tostring(errRep), "string length limit", 1, true) ~= nil, tostring(errRep))

			local okMethRep = runCode("return ('a'):rep(11)")
			sert.eq(okMethRep, false)

			local okFmt, resFmt = runCode("return string.format('%s-%d', 'hi', 42)")
			sert.eq(okFmt, true)
			sert.eq(resFmt, "hi-42")
			local okFmtFail = runCode("return string.format('%20s', 'x')")
			sert.eq(okFmtFail, false)

			local okChar = runCode("return string.char(65, 66, 67)")
			sert.eq(okChar, true)
			local okCharFail = runCode("return string.char(65,66,67,68,69,70,71,72,73,74,75)")
			sert.eq(okCharFail, false)

			if (string :: any).pack ~= nil then
				local okPackFail = runCode("return string.pack('c15', 'a')")
				sert.eq(okPackFail, false)
			end

			local okGsubFail = runCode("return string.gsub('aaaaaa', 'a', 'bb')")
			sert.eq(okGsubFail, false)

			local okConcatOp = runCode("local t = { '1234', '5678', '901' }; return t[1] .. t[2] .. t[3]")
			sert.eq(okConcatOp, false)
			local okConcatNumFail = runCode("local a, b = '123456', 78901; return a .. b")
			sert.eq(okConcatNumFail, false)
			local okConcatTblFail = runCode(
				"local a = '12345'; local b = setmetatable({}, { __concat = function() return '12345678901' end }); return a .. b"
			)
			sert.eq(okConcatTblFail, false)
			local okConcatOk, resConcatOk = runCode("local t = { '12345', '67890' }; return t[1] .. t[2]")
			sert.eq(okConcatOk, true)
			sert.eq(resConcatOk, "1234567890")

			-- maxPatternLength
			local okFind, idxFind = runCode("return string.find('hello world', 'world')")
			sert.eq(okFind, true)
			sert.eq(idxFind, 7)
			local okFindFail, errFind = runCode("return string.find('hello world', 'abcdef')")
			sert.eq(okFindFail, false)
			expect(string.find(tostring(errFind), "pattern length limit", 1, true) ~= nil, tostring(errFind))
			local okMatchFail = runCode("return ('hello'):match('abcdef')")
			sert.eq(okMatchFail, false)
			local okGmatchFail = runCode("return string.gmatch('hello', 'abcdef')")
			sert.eq(okGmatchFail, false)
			local okGsubPatFail = runCode("return string.gsub('hello', 'abcdef', 'x')")
			sert.eq(okGsubPatFail, false)

			-- maxTableSize
			local okTblCreate = runCode("return #table.create(8, 1)")
			sert.eq(okTblCreate, true)
			local okTblCreateFail, errTbl = runCode("return table.create(9, 1)")
			sert.eq(okTblCreateFail, false)
			expect(string.find(tostring(errTbl), "table size limit", 1, true) ~= nil, tostring(errTbl))
			local okTblMoveFail = runCode("return table.move({1,2,3}, 1, 3, 7, {})")
			sert.eq(okTblMoveFail, false)
			local okTblConcatLenFail = runCode("return table.concat({1,2,3,4,5,6,7,8,9}, ',')")
			sert.eq(okTblConcatLenFail, false)
			local okTblConcatStrFail = runCode("return table.concat({'123456', '78901'})")
			sert.eq(okTblConcatStrFail, false)
			local okNewTableFail = runCode("local t = {1,2,3,4,5,6,7,8,9}; return #t")
			sert.eq(okNewTableFail, false)
			local okDupTableFail = runCode("local t = {a=1,b=2,c=3,d=4,e=5,f=6,g=7,h=8,i=9}; return t.a")
			sert.eq(okDupTableFail, false)
			local okPackFail = runCode("return table.pack(1,2,3,4,5,6,7,8,9).n")
			sert.eq(okPackFail, false)
			local okPackMultiFail = runCode("local a = {1,2,3,4,5}; return table.pack(6, 7, 8, 9, table.unpack(a)).n")
			sert.eq(okPackMultiFail, false)
			local okCloneFail = runCode("local t = {1,2,3,4,5,6,7,8}; t[9] = 9; return #table.clone(t)")
			sert.eq(okCloneFail, false)
			local okCloneOk, resCloneOk = runCode("local t = {1,2,3}; return #table.clone(t)")
			sert.eq(okCloneOk, true)
			sert.eq(resCloneOk, 3)

			-- utf8.char + buffer.readstring / buffer.tostring under maxStringLength
			local okUtf8Ok, resUtf8Ok = runCode("return utf8.char(65, 66)")
			sert.eq(okUtf8Ok, true)
			sert.eq(resUtf8Ok, "AB")
			local okUtf8MultiFail = runCode("return utf8.char(table.unpack(table.create(4, 8000)))")
			sert.eq(okUtf8MultiFail, false)

			-- maxBufferSize & maxStringLength buffer string conversions
			local okBufOk = runCode("return buffer.len(buffer.create(12))")
			sert.eq(okBufOk, true)
			local okBufReadStrOk, resBufReadStrOk =
				runCode("local b = buffer.fromstring('hello'); return buffer.readstring(b, 0, 5)")
			sert.eq(okBufReadStrOk, true)
			sert.eq(resBufReadStrOk, "hello")
			local okBufToStrOk, resBufToStrOk =
				runCode("local b = buffer.fromstring('hello'); return buffer.tostring(b)")
			sert.eq(okBufToStrOk, true)
			sert.eq(resBufToStrOk, "hello")
			local okBufReadStrFail = runCode("local b = buffer.create(12); return buffer.readstring(b, 0, 11)")
			sert.eq(okBufReadStrFail, false)
			local okBufToStrFail = runCode("local b = buffer.create(12); return buffer.tostring(b)")
			sert.eq(okBufToStrFail, false)
			local okBufCreateFail, errBuf = runCode("return buffer.create(13)")
			sert.eq(okBufCreateFail, false)
			expect(string.find(tostring(errBuf), "buffer size limit", 1, true) ~= nil, tostring(errBuf))
			local okBufFromStrFail = runCode("return buffer.fromstring('1234567890123')")
			sert.eq(okBufFromStrFail, false)
		end

		-- Mode 1: createEnvironment({ globals = { resourceLimits } })
		local rlEnv = VM.createEnvironment({ resourceLimits = limits })
		checkAllGuards(function(src)
			local fn = assert(Ouro.load(src, { name = "=rl_env", env = rlEnv }))
			return pcall(fn)
		end)

		-- Mode 2: sandbox(readOnly env with resourceLimits)
		local roRlEnv = VM.createEnvironment({ readOnly = true, resourceLimits = limits })
		local sbRlEnv = VM.forkEnvironment(roRlEnv)
		checkAllGuards(function(src)
			local fn = assert(Ouro.load(src, { name = "=rl_sb", env = sbRlEnv }))
			return pcall(fn)
		end)

		-- Mode 3: LoadOptions.resourceLimits on existing plain env + cloneFunction inheritance
		local sharedPlain = VM.createEnvironment({ readOnly = true })
		checkAllGuards(function(src)
			local fn = assert(Ouro.load(src, { name = "=rl_opt", env = sharedPlain, resourceLimits = limits }))
			local cloned = assert(VM.cloneFunction(fn))
			return pcall(cloned)
		end)

		-- Mode 4: Ouro.load with resourceLimits and no env (exercises VM/init createEnvironment with envOpts)
		local fnNoEnv, errNoEnv = Ouro.load("return string.rep('a', 11)", {
			name = "=rl_noenv",
			resourceLimits = { maxStringLength = 5 },
		})
		assert(fnNoEnv ~= nil, tostring(errNoEnv))
		sert.eq(pcall(fnNoEnv), false)
	end)

	test("Verifier.verify rejects malformed constants, instruction operands, closures, and metadata", function()
		local Verifier = require("../src/VM/Internal/Verifier")
		local Opcodes = BytecodeDefs.Opcodes
		local function baseProto(overrides: { [string]: any }): Types.Proto
			local p: { [string]: any } = {
				id = 0,
				maxstacksize = 4,
				numparams = 0,
				nups = 0,
				isvararg = false,
				flags = 0,
				code = { Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) },
				kTypes = {},
				kValues = {},
				p = {},
				linedefined = 1,
			}
			for k, v in overrides do
				p[k] = v
			end
			return p :: any
		end
		local function wrapMod(protos: { Types.Proto }, mainid: number?): Types.ProtoModule
			return {
				version = Tags.LBC_VERSION_TARGET,
				typesversion = Tags.LBC_TYPE_VERSION_TARGET,
				strings = { "s" },
				mainid = mainid or 0,
				protos = protos,
			}
		end
		local badMods: { Types.ProtoModule } = {
			wrapMod({ baseProto({ kTypes = { Tags.LBC_CONSTANT_NIL }, kValues = { 1 } }) }),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_IMPORT },
					kValues = { bit32.bor(bit32.lshift(1, 30), bit32.lshift(9, 20)) },
				}),
			}),
			wrapMod({ baseProto({ kTypes = { Tags.LBC_CONSTANT_TABLE }, kValues = { { keys = { 9 }, length = 1 } } }) }),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_NIL, Tags.LBC_CONSTANT_TABLE },
					kValues = { nil, { keys = { 0 }, length = 1 } },
				}),
			}),
			wrapMod({ baseProto({ kTypes = { Tags.LBC_CONSTANT_TABLE }, kValues = { "not_table" } }) }),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = { { keys = {}, constants = { 9 }, length = 1 } },
				}),
			}),
			wrapMod({ baseProto({ code = { 0xff, Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) } }) }),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeAD(Opcodes.LOP_GETIMPORT, 10, 0),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeAD(Opcodes.LOP_GETIMPORT, 0, 5),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_NUMBER },
					kValues = { 1 },
					code = {
						Helpers.encodeAD(Opcodes.LOP_GETIMPORT, 0, 0),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeAD(Opcodes.LOP_LOADKX, 10, 0),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeAD(Opcodes.LOP_LOADKX, 0, 0),
						5,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_TABLE },
					kValues = { { keys = {}, length = 0 } },
					code = {
						Helpers.encodeAD(Opcodes.LOP_LOADKX, 0, 0),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeABC(Opcodes.LOP_GETTABLEKS, 10, 0, 0),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_NUMBER },
					kValues = { 1 },
					code = {
						Helpers.encodeABC(Opcodes.LOP_GETTABLEKS, 0, 0, 0),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeABC(Opcodes.LOP_NAMECALL, 0, 0, 0),
						5,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_NUMBER },
					kValues = { 1 },
					code = {
						Helpers.encodeABC(Opcodes.LOP_NAMECALL, 0, 0, 0),
						0,
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeAD(Opcodes.LOP_NEWCLOSURE, 10, 0),
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 5),
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					code = {
						Helpers.encodeAD(Opcodes.LOP_DUPCLOSURE, 0, 5),
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({
					kTypes = { Tags.LBC_CONSTANT_NUMBER },
					kValues = { 1 },
					code = {
						Helpers.encodeAD(Opcodes.LOP_DUPCLOSURE, 0, 0),
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}),
			wrapMod({
				baseProto({ id = 0, nups = 1 }),
				baseProto({
					id = 1,
					code = {
						Helpers.encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0),
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			}, 1),
		}
		for idx, badMod in badMods do
			local ok, err = Verifier.verify(badMod)
			sert.eq(ok, false, `badMod #{idx} must fail`)
			expect(type(err) == "string" and #(err :: string) > 0, `badMod #{idx} error`)
		end
	end)

	test(
		"enforces string metatable lock, closed math RNG escape, wrapper/resourceLimits propagation, and verifier hardening",
		function()
			local Ouro = require("../")
			local Opcodes = BytecodeDefs.Opcodes
			local Verifier = require("../src/VM/Internal/Verifier")

			-- 1. getmetatable("") == "The metatable is locked" across O0/O1/O2 and missing-arg errors
			for _, opt in { 0, 1, 2 } do
				local fn = assert(Ouro.load(
					[[
					local mt = getmetatable("")
					local okGm, errGm = pcall(getmetatable)
					local okRg, errRg = pcall(rawget, {})
					local okNx, errNx = pcall(next)
					return mt, okGm, tostring(errGm), okRg, tostring(errRg), okNx, tostring(errNx)
				]],
					{ name = "=mt_lock_" .. tostring(opt), compile = { optimizationLevel = opt } }
				))
				local mt, okGm, errGm, okRg, errRg, okNx, errNx = fn()
				sert.eq(mt, "The metatable is locked")
				sert.eq(okGm, false)
				expect(string.find(errGm, "missing argument #1", 1, true) ~= nil, errGm)
				sert.eq(okRg, false)
				expect(string.find(errRg, "missing argument #2", 1, true) ~= nil, errRg)
				sert.eq(okNx, false)
				expect(string.find(errNx, "missing argument #1", 1, true) ~= nil, errNx)
			end

			-- 2. math = nil RNG escape closed across inheritHost = false/true and sandbox
			local envs = {
				VM.createEnvironment(),
				VM.createEnvironment({ inheritHost = true }),
				VM.forkEnvironment(VM.createEnvironment()),
			}
			for idx, env in envs do
				local fn = assert(Ouro.load(
					[[
					_G.math = nil
					return _G.math, math
				]],
					{ name = "=math_nil_" .. tostring(idx), env = env }
				))
				local gm, m = fn()
				sert.eq(gm, nil)
				sert.eq(m, nil)
			end

			-- 3. HOST_WRAPPERS and ResourceLimits propagate across rawget, next, for-in, coroutine, xpcall, namecall, and stepImportChain
			local rlEnv = VM.createEnvironment({ resourceLimits = { maxStringLength = 10, maxTableSize = 4 } })
			local propCases = {
				{
					name = "rawget_coroutine",
					src = "return rawget(_G, 'coroutine').wrap(function() return string.rep('x', 20) end)()",
				},
				{
					name = "next_string_rep",
					src = "local _, f = next({ s = string.rep }); return f('x', 20)",
				},
				{
					name = "for_in_string_rep",
					src = "for _, f in { a = string.rep } do return f('x', 20) end; return nil",
				},
				{
					name = "coroutine_create",
					src = "local co = coroutine.create(function() return string.rep('x', 20) end); local ok, res = coroutine.resume(co); assert(ok, res); return res",
				},
				{
					name = "xpcall_body",
					src = "local ok, res = xpcall(function() return string.rep('x', 20) end, function(e) return e end); assert(ok, res); return res",
				},
				{
					name = "xpcall_handler",
					src = "local ok, res = xpcall(function() error('boom') end, function() return string.rep('y', 20) end); assert(ok, res); return res",
				},
				{
					name = "resolve_namecall",
					src = "local s = 'abc'; return s:rep(10)",
				},
				{
					name = "step_import_chain",
					src = "local f = string.rep; return f('z', 20)",
				},
			}
			for _, tc in propCases do
				local pFn = assert(Ouro.load(tc.src, {
					name = "=prop_" .. tc.name,
					env = rlEnv,
					compile = { optimizationLevel = 2 },
				}))
				sert.eq(pcall(pFn :: any), false, tc.name .. " must enforce resourceLimits")
			end

			-- 4. Pre-allocation guards: string.format summed width, string.gsub L^2 vs zero-match, string.split, table.clone hash keys, table.concat
			local fmtOver = assert(Ouro.load("return string.format('%6d%6d', 1, 2)", { env = rlEnv }))
			sert.eq(pcall(fmtOver :: any), false)
			local gsubOver = assert(Ouro.load("return string.gsub('aaaaaaa', 'a', '%0%0')", { env = rlEnv }))
			sert.eq(pcall(gsubOver :: any), false)
			local gsubZeroMatch = assert(Ouro.load("return string.gsub('abcdefg', 'zzzzz', '%0%0%0')", { env = rlEnv }))
			local gmStr, gmCount = gsubZeroMatch()
			sert.eq(gmStr, "abcdefg")
			sert.eq(gmCount, 0)
			local splitOver = assert(Ouro.load("return string.split('1,2,3,4,5,6', ',')", { env = rlEnv }))
			sert.eq(pcall(splitOver :: any), false)
			local cloneOver =
				assert(Ouro.load("return table.clone({ a = 1, b = 2, c = 3, d = 4, e = 5 })", { env = rlEnv }))
			sert.eq(pcall(cloneOver :: any), false)
			local concatOver = assert(Ouro.load("return table.concat({ 'aaaa', 'bbbb', 'cccc' })", { env = rlEnv }))
			sert.eq(pcall(concatOver :: any), false)

			-- 5. Verifier hardening: invalid p.upvalues, invalid LOP_FASTPCALL target, v100 ProtoModule/binary rejection, and bad decoder throw
			local function mkMod(protos: { any }): any
				return {
					version = 14,
					typesversion = 3,
					strings = {},
					protos = protos,
					mainid = 0,
				}
			end
			local function mkProto(over: { [string]: any }): any
				local p: any = {
					id = 0,
					maxstacksize = 4,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) },
					kTypes = {},
					kValues = {},
					p = {},
					linedefined = 1,
				}
				for k, v in over do
					p[k] = v
				end
				return p
			end
			local badUvMod = mkMod({
				mkProto({
					nups = 1,
					upvalues = { 123 :: any },
				}),
			})
			sert.eq(select(1, Verifier.verify(badUvMod)), false)

			local badFastPcallMod = mkMod({
				mkProto({
					maxstacksize = 2,
					code = {
						Helpers.encodeABC(Opcodes.LOP_FASTPCALL, 0, 0, 0),
						Helpers.encodeABC(Opcodes.LOP_LOADN, 0, 1, 0),
						Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
				}),
			})
			sert.eq(select(1, Verifier.verify(badFastPcallMod)), false)

			local clsMod = assert(Compiler.compileProto("class Foo public x: number end", {
				parse = { profile = "experimental" },
			}))
			sert.eq(select(1, Ouro.Bytecode.verify(clsMod)), false)
			local clsBin = assert(Ouro.compile("class Foo public x: number end", {
				parse = { profile = "experimental" },
			}))
			sert.eq(select(1, Ouro.Bytecode.verify(clsBin)), false)
			sert.eq(select(1, VM.loadBytecode(clsBin)), nil)

			local goodBc = assert(Ouro.compile("return 1"))
			sert.throws(function()
				Ouro.Bytecode.verify(goodBc, "bad_decoder" :: any)
			end, "invalid bytecode decoder")

			-- 6. LBF_RAWGET fastcall resourceLimits, 1-arg/empty next, inheritHost getmetatable("") fallback, VM.loadProto validation, and Verifier table constants
			local rawgetRlFn = assert(
				Ouro.load(
					"local t = { f = string.rep }; return rawget(t, 'f')('x', 20)",
					{ name = "=rawget_fc_rl", env = rlEnv, compile = { optimizationLevel = 2 } }
				)
			)
			sert.eq(pcall(rawgetRlFn :: any), false)

			local nextEdgeFn = assert(Ouro.load([[
				local k, v = next({ a = 1 })
				local ek, ev = next({})
				return k, v, ek, ev
			]]))
			local nk, nv, nek, nev = nextEdgeFn()
			sert.eq(nk, "a")
			sert.eq(nv, 1)
			sert.eq(nek, nil)
			sert.eq(nev, nil)

			local inhEnv = VM.createEnvironment({ inheritHost = true })
			local inhGmFn = assert(Ouro.load("_G.getmetatable = nil; return getmetatable('')", { env = inhEnv }))
			sert.eq(inhGmFn(), "The metatable is locked")

			sert.throws(function()
				VM.loadProto(123 :: any)
			end, "ProtoModule table expected")
			local badFrozenStrMod = table.freeze({
				version = 14,
				typesversion = 3,
				strings = "bad" :: any,
				protos = table.freeze({}),
				mainid = 0,
			})
			sert.eq(select(1, VM.loadProto(badFrozenStrMod :: any)), nil)

			local nonScalarTblMod = mkMod({
				mkProto({
					kTypes = { Tags.LBC_CONSTANT_NUMBER, Tags.LBC_CONSTANT_TABLE },
					kValues = { 1, { keys = { 1 }, length = 1 } },
				}),
			})
			sert.eq(select(1, Verifier.verify(nonScalarTblMod)), false)

			local badTblWithConstMod = mkMod({
				mkProto({
					kTypes = { Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = { "bad" :: any },
				}),
			})
			sert.eq(select(1, Verifier.verify(badTblWithConstMod)), false)

			local oobTblWithConstMod = mkMod({
				mkProto({
					kTypes = { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = { "k", { keys = { 99 }, constants = { 0 }, length = 1 } },
				}),
			})
			sert.eq(select(1, Verifier.verify(oobTblWithConstMod)), false)

			local badHeaderMod = mkMod({ mkProto({ maxstacksize = -1 }) })
			sert.eq(select(1, Verifier.verify(badHeaderMod)), false)
			sert.throws(function()
				Verifier.verify(123 :: any)
			end, "string, buffer, or ProtoModule expected")
			sert.eq(
				select(
					1,
					Verifier.verify(
						{ version = 14, typesversion = 3, strings = {}, protos = 123 :: any, mainid = 0 } :: any
					)
				),
				false
			)
			sert.eq(
				select(
					1,
					Verifier.verify(
						{ version = 14, typesversion = 3, strings = {}, protos = { mkProto({}) }, mainid = 99 } :: any
					)
				),
				false
			)
		end
	)

	test("blocks ReDoS attacks across all pattern APIs and preserves PatternMatch parity", function()
		local Ouro = require("../")
		local redosLimits: Ouro.ResourceLimits = {
			maxStringLength = 65_536,
			maxTableSize = 10_000,
			maxBufferSize = 65_536,
			maxPatternLength = 256,
			maxPatternSteps = 50_000,
		}
		local redosCases: { { name: string, src: string } } = {
			{
				name = "lazy_miss_find",
				src = [[return string.find(string.rep("a", 60000), ".-b")]],
			},
			{
				name = "lazy_miss_method",
				src = [[return (string.rep("a", 60000)):match(".-b")]],
			},
			{
				name = "balanced_quadratic",
				src = [[return string.find(string.rep("(", 60000), "%b()")]],
			},
			{
				name = "frontier_lazy",
				src = [[return string.find(string.rep("a", 60000), ".-%f[b]")]],
			},
			{
				name = "exponential_optional",
				src = [[return string.find(string.rep("a", 30), string.rep("a?", 25) .. string.rep("a", 25) .. "b")]],
			},
			{
				name = "gmatch_lazy",
				src = [[
					for m in string.gmatch(string.rep("a", 60000), ".-b") do
						return m
					end
					return nil
				]],
			},
			{
				name = "gsub_lazy",
				src = [[return string.gsub(string.rep("a", 60000), ".-b", "x")]],
			},
		}
		for _, tc in redosCases do
			local t0 = os.clock()
			local fn = assert(Ouro.load(tc.src, { name = "=" .. tc.name, resourceLimits = redosLimits }))
			local ok, err = pcall(fn)
			local dt = os.clock() - t0
			sert.eq(ok, false, tc.name .. " should abort")
			expect(
				string.find(tostring(err), "pattern complexity limit exceeded", 1, true) ~= nil,
				tc.name .. ": " .. tostring(err)
			)
			expect(dt < 0.25, tc.name .. " took too long: " .. tostring(dt))
		end

		-- PatternMatch parity against host string library
		local paritySrc = [=[
			local out = {}
			local a, b, c = string.find("hello world 123!", "(%a+)%s+(%d+)%p")
			out[#out + 1] = table.concat({ tostring(a), tostring(b), tostring(c) }, ",")
			local p1, p2, p3 = string.match("foo  () bar", "(%a+)()%s+(%a+)")
			out[#out + 1] = table.concat({ tostring(p1), tostring(p2), tostring(p3) }, ",")
			local br = string.match("a=(1+(2*3))!", "%b()")
			out[#out + 1] = tostring(br)
			local fr = string.match("  abc123", "%f[%a]%a+")
			out[#out + 1] = tostring(fr)
			local gm = {}
			for k, v in string.gmatch("a=1, b=2, c=3", "(%w+)=(%d+)") do
				gm[#gm + 1] = k .. ":" .. v
			end
			out[#out + 1] = table.concat(gm, ";")
			local g2 = {}
			for x in string.gmatch("ab", ".-") do
				g2[#g2 + 1] = "[" .. x .. "]"
			end
			out[#out + 1] = table.concat(g2, "")
			local s1, n1 = string.gsub("hello world", "(%a+)", function(w) return string.upper(w) end, 1)
			local s2, n2 = string.gsub("ab", "a?", "X")
			local s3, n3 = string.gsub("k1 k2 k3", "(k%d)", { k1 = "A", k2 = false })
			local s4, n4 = string.gsub("x=1, y=2", "(%w+)=(%d+)", "%2:%1(%%)(%0)")
			out[#out + 1] = s1 .. "#" .. tostring(n1)
			out[#out + 1] = s2 .. "#" .. tostring(n2)
			out[#out + 1] = s3 .. "#" .. tostring(n3)
			out[#out + 1] = s4 .. "#" .. tostring(n4)
			out[#out + 1] = tostring(string.find("a[]b", "%b[]")) .. "," .. tostring(string.match("a]b", "[^]]+"))
			out[#out + 1] = tostring(string.match("aba", "(%a)%a%1"))
			out[#out + 1] = tostring(string.find("a^b$c", "^b$", 2, true))
			out[#out + 1] = tostring(string.gsub("aba", "a", 99))
			return table.concat(out, "|")
		]=]
		local hostFn = assert(Ouro.load(paritySrc, { name = "=pat_host", resourceLimits = false }))
		local rlFn = assert(Ouro.load(paritySrc, { name = "=pat_rl", resourceLimits = redosLimits }))
		sert.eq(rlFn(), hostFn())
	end)

	test("blocks pre-allocation OOM bombs, tightening ResourceLimits, table bypasses, and cumulative memory", function()
		local Ouro = require("../")
		local tightLimits: Ouro.ResourceLimits = {
			maxStringLength = 512,
			maxTableSize = 100,
			maxBufferSize = 512,
			maxPatternLength = 64,
			maxPatternSteps = 100_000,
			maxMemoryBytes = 8_192,
		}
		local function runExpectFail(src: string, errSub: string, opts: Ouro.LoadOptions?)
			local fn = assert(Ouro.load(src, opts or { name = "=oom_guard", resourceLimits = tightLimits }))
			local ok, err = pcall(fn)
			sert.eq(ok, false, "expected fail: " .. src)
			expect(string.find(tostring(err), errSub, 1, true) ~= nil, tostring(err))
		end

		runExpectFail(
			[[return string.gsub(string.rep("a", 200), "a", { a = string.rep("b", 500) })]],
			"string length limit exceeded"
		)
		runExpectFail(
			[[return string.gsub(string.rep("a", 200), "a", function() return string.rep("b", 500) end)]],
			"string length limit exceeded"
		)
		runExpectFail(
			[[local s = string.rep("x", 200); return string.format("%s%s%s", s, s, s)]],
			"string length limit exceeded"
		)
		runExpectFail(
			[[local s = string.rep("\0", 150); return string.format("%q", s)]],
			"string length limit exceeded"
		)
		runExpectFail([[return string.format("%f%f", 1e308, 1e308)]], "string length limit exceeded")
		runExpectFail([[return string.format("%1000d", 1)]], "string length limit exceeded")
		runExpectFail(
			[[if not string.pack then error("string length limit exceeded") end; return string.pack("zzzz", string.rep("a", 150), string.rep("b", 150), string.rep("c", 150), string.rep("d", 150))]],
			"string length limit exceeded"
		)
		runExpectFail(
			[[if not string.pack then error("string length limit exceeded") end; return string.pack("c600", "a")]],
			"string length limit exceeded"
		)
		runExpectFail([[return string.split(string.rep("1", 500), 1)]], "table size limit exceeded")
		runExpectFail(
			[[local args = table.create(90, 0x1F600); return utf8.char(table.unpack(args))]],
			"string length limit exceeded",
			{
				name = "=utf8_char",
				resourceLimits = { maxStringLength = 300, maxTableSize = 200 },
			}
		)
		if os and os.date then
			runExpectFail([[return os.date(string.rep("%c", 300), 0)]], "string length limit exceeded")
		end

		-- Tightening LoadOptions.resourceLimits over an env with looser ResourceLimits
		local looseEnv = VM.createEnvironment({
			readOnly = true,
			resourceLimits = { maxStringLength = 10_000, maxTableSize = 10_000 },
		})
		local tightenedFn = assert(Ouro.load([[return ("x"):rep(20)]], {
			name = "=tighten",
			env = looseEnv,
			resourceLimits = { maxStringLength = 10 },
		}))
		local okTight, errTight = pcall(tightenedFn)
		sert.eq(okTight, false)
		expect(string.find(tostring(errTight), "string length limit exceeded", 1, true) ~= nil, tostring(errTight))

		-- table.insert and table.move (including negative dst bypass) enforce maxTableSize
		runExpectFail(
			[[
			local t = {}
			for i = 1, 150 do
				table.insert(t, i)
			end
			return #t
		]],
			"table size limit exceeded"
		)
		runExpectFail(
			[[
			local t = {}
			for i = 1, 150 do
				table.insert(t, 1, i)
			end
			return #t
		]],
			"table size limit exceeded"
		)
		runExpectFail(
			[[
			local src = table.create(80, 1)
			local t = {}
			table.move(src, 1, 80, -90, t)
			table.move(src, 1, 80, 1, t)
			return #t
		]],
			"table size limit exceeded"
		)

		-- table.concat and table.clone use rawlen/rawget without invoking __index/__len, and concat obeys instructionLimit
		local rawSafeFn = assert(Ouro.load(
			[[
			local t = setmetatable({ "a", "b" }, {
				__index = function() error("should_not_index") end,
				__len = function() error("should_not_len") end,
			})
			local c = table.clone(t)
			return table.concat(t, ","), rawlen(c)
		]],
			{ name = "=raw_tbl", resourceLimits = tightLimits }
		))
		local joined, clonedLen = rawSafeFn()
		sert.eq(joined, "a,b")
		sert.eq(clonedLen, 2)

		local concatLimitFn = assert(Ouro.load(
			[[
			local t = table.create(500000, "")
			return table.concat(t)
		]],
			{
				name = "=concat_insn",
				instructionLimit = 20_000,
				resourceLimits = { maxStringLength = 65_536 },
			}
		))
		local okConcatInsn, errConcatInsn = pcall(concatLimitFn)
		sert.eq(okConcatInsn, false)
		expect(
			string.find(tostring(errConcatInsn), "instruction limit exceeded", 1, true) ~= nil,
			tostring(errConcatInsn)
		)

		-- Cumulative maxMemoryBytes + VM.resetBudget
		local memRetainFn = assert(Ouro.load(
			[[
			local keep = {}
			for i = 1, 40 do
				keep[i] = string.rep("x", 300) .. tostring(i)
			end
			return #keep
		]],
			{
				name = "=mem_cap",
				resourceLimits = { maxStringLength = 10_000, maxMemoryBytes = 4_096 },
			}
		))
		local okMem, errMem = pcall(memRetainFn)
		sert.eq(okMem, false)
		expect(string.find(tostring(errMem), "memory limit exceeded", 1, true) ~= nil, tostring(errMem))

		local entryGrowFn = assert(Ouro.load(
			[[
			local t = {}
			for i = 1, 200 do
				rawset(t, i, i)
			end
			return #t
		]],
			{
				name = "=entry_mem",
				resourceLimits = { maxMemoryBytes = 2_048 },
			}
		))
		sert.eq(pcall(entryGrowFn), false)
		sert.eq(VM.resetBudget(entryGrowFn), true)
		sert.eq(pcall(entryGrowFn), false)

		-- High-level Ouro.run / Ouro.sandbox enable resourceLimits by default; low-level Ouro.load has no hidden coupling
		local okRunRl, errRunRl = Ouro.run([[return ("a"):rep(2000000)]])
		sert.eq(okRunRl, false)
		expect(string.find(tostring(errRunRl), "string length limit exceeded", 1, true) ~= nil, tostring(errRunRl))

		local lowLevelInsnFn = assert(Ouro.load([[return #("a"):rep(1200000)]], {
			name = "=low_level_no_hidden_rl",
			instructionLimit = 50_000,
		}))
		sert.eq(lowLevelInsnFn(), 1_200_000)

		local explicitRlFn = assert(Ouro.load([[return ("a"):rep(2000000)]], {
			name = "=explicit_rl",
			instructionLimit = 50_000,
			resourceLimits = Ouro.PRESETS.balanced.resourceLimits,
		}))
		local okExplicitRl, errExplicitRl = pcall(explicitRlFn)
		sert.eq(okExplicitRl, false)
		expect(
			string.find(tostring(errExplicitRl), "string length limit exceeded", 1, true) ~= nil,
			tostring(errExplicitRl)
		)
	end)

	test("hardens Verifier, Disassembler, and loadProto against malformed modules (A1-A3)", function()
		local Ouro = require("../")
		local Verifier = require("../src/VM/Internal/Verifier")
		local Opcodes = BytecodeDefs.Opcodes
		local function mkProto(over: { [string]: any }): any
			local p: { [string]: any } = {
				id = 0,
				maxstacksize = 4,
				numparams = 0,
				nups = 0,
				isvararg = false,
				flags = 0,
				code = { Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) },
				kTypes = {},
				kValues = {},
				p = {},
				linedefined = 1,
			}
			for k, v in over do
				p[k] = v
			end
			return p
		end

		-- A1: negative mainid and array-hole mainid rejected by Verifier and VM.loadProto
		local negMainMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			protos = { mkProto({}) },
			mainid = -1,
		}
		sert.eq(select(1, Verifier.verify(negMainMod)), false)
		sert.eq(select(1, VM.loadProto(negMainMod)), nil)

		local holeProtos: { [number]: any } = {}
		holeProtos[1] = mkProto({ id = 0 })
		holeProtos[3] = mkProto({ id = 2 })
		local holeMainMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			protos = holeProtos,
			mainid = 2,
		}
		sert.eq(select(1, Verifier.verify(holeMainMod)), false)
		sert.eq(select(1, VM.loadProto(holeMainMod)), nil)

		-- A2: cyclic Table and Import constants in Bytecode.disassemble do not stack overflow
		local cyclicTbl: any = { length = 1, keys = {} }
		cyclicTbl.keys[1] = 0
		local cyclicMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			protos = {
				mkProto({
					kTypes = { Tags.LBC_CONSTANT_TABLE },
					kValues = { cyclicTbl },
				}),
			},
			mainid = 0,
		}
		local okDisTbl, disTbl = pcall(
			Ouro.Bytecode.disassemble,
			cyclicMod,
			{ flags = Ouro.Bytecode.DumpFlags.Constants } :: Ouro.DisassembleOptions
		)
		sert.eq(okDisTbl, true)
		expect(string.find(tostring(disTbl), "<cycle>", 1, true) ~= nil, tostring(disTbl))

		local impSelf = bit32.bor(bit32.lshift(1, 30), bit32.lshift(0, 20))
		local cyclicImpMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			protos = {
				mkProto({
					kTypes = { Tags.LBC_CONSTANT_IMPORT },
					kValues = { impSelf },
				}),
			},
			mainid = 0,
		}
		local okDisImp, disImp = pcall(
			Ouro.Bytecode.disassemble,
			cyclicImpMod,
			{ flags = Ouro.Bytecode.DumpFlags.Constants } :: Ouro.DisassembleOptions
		)
		sert.eq(okDisImp, true)
		expect(string.find(tostring(disImp), "<cycle>", 1, true) ~= nil, tostring(disImp))

		-- A3: out-of-range Proto.code words, invalid header fields, and frozen-outer/mutable-inner table constants
		local badInsnMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			protos = { mkProto({ code = { math.huge, -5, Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) } }) },
			mainid = 0,
		}
		sert.eq(select(1, Verifier.verify(badInsnMod)), false)

		local badFlagsMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			protos = { mkProto({ flags = 999 }) },
			mainid = 0,
		}
		sert.eq(select(1, Verifier.verify(badFlagsMod)), false)

		local bc = assert(Ouro.compile("local t = { a = 1, b = 2 }; return t.a + t.b"))
		local pm = assert(Ouro.Bytecode.deserialize(bc))
		local origKeys: any = nil
		for i, kt in pm.protos[pm.mainid + 1].kTypes do
			if kt == Tags.LBC_CONSTANT_TABLE then
				local kv = pm.protos[pm.mainid + 1].kValues[i]
				table.freeze(kv) -- outer frozen, inner kv.keys still mutable
				origKeys = kv.keys
				break
			end
		end
		local frozenOuterFn = assert(VM.loadProto(pm))
		if origKeys ~= nil then
			origKeys[1] = 999999
		end
		sert.eq(frozenOuterFn(), 3)
	end)

	test("hardens compiler against DAG explosions, inline bombs, and directive escalation (B1-B6)", function()
		local Ouro = require("../")

		-- B1: exponential type alias DAG compiles quickly
		local tLines = { "type A0 = number | string" }
		for i = 1, 14 do
			tLines[#tLines + 1] = string.format("type A%d = (A%d | A%d) & (A%d | boolean)", i, i - 1, i - 1, i - 1)
		end
		tLines[#tLines + 1] = "local x: A14 = 1; return x"
		local t0 = os.clock()
		local typeDagBc, typeDagErr =
			Ouro.compile(table.concat(tLines, "\n"), { optimizationLevel = 2, typeInfoLevel = 1 })
		assert(typeDagBc ~= nil, tostring(typeDagErr))
		expect(os.clock() - t0 < 0.5, "type alias DAG took too long")

		-- B2: shouldShareClosure DAG at default O1 compiles quickly
		local cLines = { "local f0 = function() return 1 end" }
		for i = 1, 35 do
			cLines[#cLines + 1] = string.format("local f%d = function() return f%d, f%d end", i, i - 1, i - 1)
		end
		cLines[#cLines + 1] = "return f35"
		local c0 = os.clock()
		local closureDagBc, closureDagErr = Ouro.compile(table.concat(cLines, "\n"), { optimizationLevel = 1 })
		assert(closureDagBc ~= nil, tostring(closureDagErr))
		expect(os.clock() - c0 < 0.5, "shouldShareClosure DAG took too long")

		-- B3: canResolveBuiltinInit DAG at O2 compiles quickly
		local bLines = { "local a0 = math" }
		for i = 1, 40 do
			bLines[#bLines + 1] = string.format("local a%d = a%d or a%d", i, i - 1, i - 1)
		end
		bLines[#bLines + 1] = "return a40.abs(-7)"
		local b0 = os.clock()
		local builtinDagBc, builtinDagErr = Ouro.compile(table.concat(bLines, "\n"), { optimizationLevel = 2 })
		assert(builtinDagBc ~= nil, tostring(builtinDagErr))
		expect(os.clock() - b0 < 0.5, "canResolveBuiltinInit DAG took too long")

		-- B4: multi-level inline bomb respects maxInstructions cleanly
		local iLines = { "local function f0() local s = 0; s += 1; s += 2; s += 3; return s end" }
		for i = 1, 14 do
			iLines[#iLines + 1] = string.format("local function f%d() return f%d() + f%d() end", i, i - 1, i - 1)
		end
		iLines[#iLines + 1] = "return f14()"
		local inlineBombSrc = table.concat(iLines, "\n")
		local bombBc, bombErr = Ouro.compile(inlineBombSrc, { optimizationLevel = 2, maxInstructions = 2_000 })
		sert.eq(bombBc, nil)
		expect(string.find(tostring(bombErr), "instruction limit", 1, true) ~= nil, tostring(bombErr))
		local loadBombFn, loadBombErr = Ouro.load(inlineBombSrc, {
			instructionLimit = 50_000,
			compile = { optimizationLevel = 2, maxInstructions = 2_000 },
		})
		sert.eq(loadBombFn, nil)
		expect(string.find(tostring(loadBombErr), "instruction limit", 1, true) ~= nil, tostring(loadBombErr))

		-- B5: allowDirectives = false & budgeted Ouro.load clamp escalation without mutating shared defaults
		local dirSrc = "--!optimize 2\n--!native\n@native local function f() local x = 1; return x end; return f()"
		local clampedRes =
			Ouro.compileResult(dirSrc, { optimizationLevel = 0, typeInfoLevel = 0, allowDirectives = false })
		sert.eq(clampedRes.status, "ok")
		local pmClamped = assert(clampedRes.builder):toProtoModule()
		local mainK = pmClamped.protos[pmClamped.mainid + 1]
		sert.eq(if mainK.typeinfo ~= nil then #mainK.typeinfo else 0, 0)

		-- Subsequent default compile must still work normally (sharedDefaultOpts unmutated)
		local normalFn = assert(Ouro.load("return 40 + 2"))
		sert.eq(normalFn(), 42)
		-- High-level Sandbox defaults to allowDirectives = false ("strict"/"balanced") and explicit opt-in
		local sbClamped = Ouro.sandbox({ preset = "balanced" })
		sert.eq(sbClamped.allowDirectives, false)
		local sbDirBc = assert(sbClamped:compile(dirSrc, { optimizationLevel = 0, typeInfoLevel = 0 }))
		local sbDirMod = assert(Ouro.Bytecode.deserialize(sbDirBc))
		local sbMainProto = sbDirMod.protos[sbDirMod.mainid + 1]
		sert.eq(if sbMainProto.typeinfo ~= nil then #sbMainProto.typeinfo else 0, 0)
		local okRunDir, runDirVal = Ouro.run("--!optimize 2\nreturn 10", { instructionLimit = 500 })
		sert.eq(okRunDir, true)
		sert.eq(runDirVal, 10)

		-- B6: constant table lookup at O2 and unrolled loop inside inlined function
		local kFields = {}
		for i = 1, 2000 do
			kFields[i] = string.format("k%d = %d", i, i)
		end
		local kTblSrc = "local t = {" .. table.concat(kFields, ",") .. "}; return t.k1 + t.k2000"
		local k0 = os.clock()
		local kFn = assert(Ouro.load(kTblSrc, { compile = { optimizationLevel = 2 } }))
		sert.eq(kFn(), 2001)
		expect(os.clock() - k0 < 0.5, "constant table indexing took too long")

		local unrollSrc = [[
			local function inner(flag)
				if flag then
					local s = 0
					for i = 1, 4 do
						s += i
					end
					return s
				end
				return 99
			end
			return inner(true), inner(false)
		]]
		local uFn = assert(Ouro.load(unrollSrc, { compile = { optimizationLevel = 2 } }))
		local u1, u2 = uFn()
		sert.eq(u1, 10)
		sert.eq(u2, 99)
	end)

	test("closes VM metamethod, readonly, abort, traceback, reentry, clone, and string-method gaps (C1-C9)", function()
		local Ouro = require("../")

		-- C1: metamethod ctx.insnCount clobbering across __add/__index/__newindex/__concat/__len/__tostring/__lt/__eq
		local metaCountSrc = [[
			local calls = 0
			local mt = {}
			local function burn()
				calls += 1
				local x = 0
				for i = 1, 40 do x += i end
				return x
			end
			mt.__add = function(a, b) burn(); return a end
			mt.__index = function(t, k) return burn() end
			mt.__newindex = function(t, k, v) burn() end
			mt.__concat = function(a, b) burn(); return a end
			mt.__len = function(a) return burn() end
			mt.__tostring = function(a) burn(); return "obj" end
			mt.__lt = function(a, b) burn(); return false end
			mt.__eq = function(a, b) burn(); return false end
			local o1 = setmetatable({}, mt)
			local o2 = setmetatable({}, mt)
			for i = 1, 10000 do
				local _ = o1 + 1
				local _ = o1.foo
				o1.bar = i
				local _ = o1 .. "x"
				local _ = #o1
				local _ = tostring(o1)
				local _ = o1 < o2
				local _ = o1 == o2
			end
			return calls
		]]
		local c1Fn = assert(Ouro.load(metaCountSrc, { name = "=c1_meta", instructionLimit = 3_000 }))
		local okC1, errC1 = pcall(c1Fn)
		sert.eq(okC1, false)
		expect(string.find(tostring(errC1), "instruction limit exceeded", 1, true) ~= nil, tostring(errC1))

		-- C2: readOnly + inheritHost shared baseEnv rejects table.insert/move/remove/sort mutations on _G
		local roInheritEnv = VM.createEnvironment({ inheritHost = true, readOnly = true })
		for _, opSrc in
			{
				"table.insert(_G, 1)",
				"table.remove(_G, 1)",
				"table.move({ 1 }, 1, 1, 1, _G)",
				"table.sort(_G)",
			}
		do
			local mFn = assert(Ouro.load(opSrc, { name = "=c2_ro", env = roInheritEnv }))
			local okM, errM = pcall(mFn)
			sert.eq(okM, false, opSrc)
			expect(string.find(string.lower(tostring(errM)), "readonly", 1, true) ~= nil, tostring(errM))
		end

		-- C3: interrupt() custom error uncatchable; spoofed limit error IS catchable; xpcall handler abort propagates
		local intrThrowsFn = assert(Ouro.load(
			[[
			local p = pcall
			local ok1 = pcall(function() for i = 1, 10000 do end end)
			local ok2 = p(function() for i = 1, 10000 do end end)
			local ok3 = xpcall(function() for i = 1, 10000 do end end, function(e) return "handled:" .. tostring(e) end)
			return ok1, ok2, ok3
		]],
			{
				name = "=c3_intr",
				interruptInterval = 100,
				interrupt = function()
					error("host_custom_interrupt", 0)
				end,
			}
		))
		local okIntrCall, errIntrCall = pcall(intrThrowsFn)
		sert.eq(okIntrCall, false)
		expect(string.find(tostring(errIntrCall), "host_custom_interrupt", 1, true) ~= nil, tostring(errIntrCall))

		local spoofFn = assert(Ouro.load(
			[[
			local ok, err = pcall(error, "instruction limit exceeded", 0)
			return ok, err
		]],
			{ name = "=c3_spoof", instructionLimit = 10_000 }
		))
		local spoofOk, spoofErr = spoofFn()
		sert.eq(spoofOk, false)
		sert.eq(spoofErr, "instruction limit exceeded")

		local xpcallHandlerAbortFn = assert(Ouro.load(
			[[
			return xpcall(function() error("boom") end, function()
				while true do end
			end)
		]],
			{ name = "=c3_xph", instructionLimit = 500 }
		))
		local okXph, errXph = pcall(xpcallHandlerAbortFn)
		sert.eq(okXph, false)
		expect(string.find(tostring(errXph), "instruction limit exceeded", 1, true) ~= nil, tostring(errXph))

		-- C4: debug.traceback, pcall(error), __concat, and debug.info bounds
		local c4Limits: Ouro.ResourceLimits = { maxStringLength = 80, maxTableSize = 100 }
		local okTb = pcall(assert(Ouro.load([[return debug.traceback(string.rep("x", 60))]], {
			resourceLimits = c4Limits,
		})))
		sert.eq(okTb, false)

		local okConcatMeta = pcall(assert(Ouro.load(
			[[
			local o = setmetatable({}, { __concat = function() return string.rep("z", 70) end })
			return string.rep("y", 30) .. o .. ""
		]],
			{ resourceLimits = c4Limits }
		)))
		sert.eq(okConcatMeta, false)
		local okConcatMetaRet = pcall(assert(Ouro.load(
			[[
			local o = setmetatable({}, { __concat = function() return string.rep("z", 90) end })
			return o .. "x"
		]],
			{ resourceLimits = c4Limits }
		)))
		sert.eq(okConcatMetaRet, false)

		local okDbgInfo, errDbgInfo = pcall(assert(Ouro.load(
			[[
			return debug.info(1, string.rep("s", 10000))
		]],
			{ name = "=c4_info" }
		)))
		sert.eq(okDbgInfo, false)
		expect(string.find(tostring(errDbgInfo), "duplicate option", 1, true) ~= nil, tostring(errDbgInfo))

		-- C6: pairs returns vmNext; GETTABLEN/ipairs/pairs wrap extracted host functions
		local c6Fn = assert(Ouro.load(
			[[
			local arr = { string.rep }
			local t = { [1] = string.rep }
			local _, vPair
			for k, v in pairs(t) do
				if k == 1 then vPair = v end
			end
			local _, vIpair
			for _, v in ipairs(arr) do
				vIpair = v
			end
			local vIdx = arr[1]
			local ok1 = pcall(vPair, "a", 20)
			local ok2 = pcall(vIpair, "a", 20)
			local ok3 = pcall(vIdx, "a", 20)
			return pairs({}) == next, ok1, ok2, ok3
		]],
			{ resourceLimits = { maxStringLength = 5 } }
		))
		local isVmNext, okP, okIp, okIdx = c6Fn()
		sert.eq(isVmNext, true)
		sert.eq(okP, false)
		sert.eq(okIp, false)
		sert.eq(okIdx, false)

		-- C7: recursive metamethod host reentry capped cleanly at VM call stack overflow instead of C stack overflow
		local c7Fn = assert(Ouro.load(
			[[
			local mt = {}
			mt.__add = function(a, b) return a + b end
			local o = setmetatable({}, mt)
			return o + o
		]],
			{ name = "=c7_reentry", callLimit = 500 }
		))
		local okC7, errC7 = pcall(c7Fn)
		sert.eq(okC7, false)
		expect(string.find(tostring(errC7), "stack overflow", 1, true) ~= nil, tostring(errC7))
		sert.eq(string.find(tostring(errC7), "C stack overflow", 1, true), nil)

		-- C8: coroutine host stdlib error does not leak host RuntimeEnv.luau path
		local c8Fn = assert(Ouro.load(
			[[
			local co = coroutine.create(math.random)
			local ok, err = coroutine.resume(co, 0)
			return ok, err
		]],
			{ name = "=c8_co" }
		))
		local okC8, errC8 = c8Fn()
		sert.eq(okC8, false)
		sert.eq(string.find(tostring(errC8), "RuntimeEnv", 1, true), nil)

		-- C9: VM.cloneFunction merges partial LoadOptions over origCtx
		local c9Orig = assert(Ouro.load(
			[[
			local s = 0
			for i = 1, 1000 do s += i end
			return s
		]],
			{ name = "=c9_orig", instructionLimit = 50, resourceLimits = { maxStringLength = 10 } }
		))
		local c9Renamed = assert(VM.cloneFunction(c9Orig, { name = "=c9_renamed" }))
		local okC9, errC9 = pcall(c9Renamed)
		sert.eq(okC9, false)
		expect(string.find(tostring(errC9), "instruction limit exceeded", 1, true) ~= nil, tostring(errC9))
		expect(string.find(tostring(errC9), "c9_renamed", 1, true) ~= nil, tostring(errC9))

		-- Decision #5: omitting "string" from libraries blocks string method calls and indexing
		local noStrEnv = VM.createEnvironment({ libraries = { "base", "math" } })
		local strMethodFn = assert(Ouro.load([[return ("a"):rep(5)]], { name = "=no_str_method", env = noStrEnv }))
		local okStrM, errStrM = pcall(strMethodFn)
		sert.eq(okStrM, false)
		expect(string.find(tostring(errStrM), "string", 1, true) ~= nil, tostring(errStrM))

		local strIdxFn = assert(Ouro.load([[return ("").find]], { name = "=no_str_idx", env = noStrEnv }))
		local okStrI, errStrI = pcall(strIdxFn)
		sert.eq(okStrI, false)
		expect(string.find(tostring(errStrI), "string", 1, true) ~= nil, tostring(errStrI))

		local sbNoStr = VM.forkEnvironment(VM.createEnvironment({ libraries = { "base" }, readOnly = true }))
		local sbStrFn = assert(Ouro.load([[return ("abc"):upper()]], { name = "=sb_no_str", env = sbNoStr }))
		sert.eq(pcall(sbStrFn), false)
	end)

	test(
		"blocks cross-sandbox getfenv/setfenv/debug.info/traceback escapes while preserving same-sandbox parity",
		function()
			local Ouro = require("../")
			local priv = Ouro.sandbox({
				preset = "trusted",
				globals = { SECRET = "TOP_SECRET_42" },
			})
			local untrusted = Ouro.sandbox({
				preset = "trusted",
				libraries = { "base", "debug", "coroutine" },
			})

			-- Direct & pcall-wrapped stack inspection across sandbox boundary
			local evilFn = assert(untrusted:load(
				[[
			local okG2, e2 = pcall(getfenv, 2)
			local okG3, e3 = pcall(getfenv, 3)
			local okS3 = pcall(setfenv, 3, { pwn = true })
			local f2 = debug.info(2, "f")
			local s2 = debug.info(2, "s")
			local okI3, f3 = pcall(debug.info, 3, "f")
			local tb = debug.traceback("guest")
			local e0 = getfenv(0)
			return {
				g2Secret = okG2 and type(e2) == "table" and e2.SECRET or nil,
				g3Secret = okG3 and type(e3) == "table" and e3.SECRET or nil,
				s3 = okS3,
				f2 = f2,
				s2Src = s2,
				f3 = okI3 and f3 or nil,
				tb = tb,
				e0Secret = e0 and e0.SECRET or nil,
			}
		]],
				{ name = "=evil_guest" }
			))

			-- Callback function from privileged sandbox passed into untrusted sandbox
			local privCallback = assert(priv:load(
				[[
			return function()
				return SECRET
			end
		]],
				{ name = "=priv_cb" }
			))()

			local probeCb = assert(untrusted:load(
				[[
			return function(cb)
				local e = getfenv(cb)
				local okSet = pcall(setfenv, cb, { SECRET = "FORGED" })
				local src, line, name = debug.info(cb, "sln")
				return e.SECRET, okSet, src, line, name
			end
		]],
				{ name = "=probe_cb" }
			))()

			-- Dead coroutine from privileged sandbox inspected by untrusted sandbox
			local deadPrivCo = assert(priv:load(
				[[
			local co = coroutine.create(function()
				error("priv_boom")
			end)
			coroutine.resume(co)
			return co
		]],
				{ name = "=priv_dead_co" }
			))()

			local probeDeadCo = assert(untrusted:load(
				[[
			return function(co)
				local f = debug.info(co, 0, "f")
				local tb = debug.traceback(co)
				return f, tb
			end
		]],
				{ name = "=probe_dead" }
			))()

			priv:set("callEvil", evilFn)
			local privRunner = assert(priv:load(
				[[
			setfenv(0, { SECRET = "THREAD_ENV_SECRET" })
			return callEvil()
		]],
				{ name = "=priv_host_chunk" }
			))
			local okRun, res = pcall(privRunner)
			sert.eq(okRun, true, tostring(res))
			sert.eq(res.g2Secret, nil)
			sert.eq(res.g3Secret, nil)
			sert.eq(res.s3, false)
			sert.eq(res.f2, nil)
			sert.eq(res.s2Src, nil)
			sert.eq(res.f3, nil)
			sert.eq(res.e0Secret, nil)
			sert.eq(string.find(res.tb, "priv_host_chunk", 1, true), nil)

			local cbSecret, cbOkSet, cbSrc, cbLine, cbName = probeCb(privCallback)
			sert.eq(cbSecret, nil)
			sert.eq(cbOkSet, false)
			sert.eq(cbSrc, "[C]")
			sert.eq(cbLine, -1)
			sert.eq(cbName, "")

			local deadF, deadTb = probeDeadCo(deadPrivCo)
			sert.eq(deadF, nil)
			sert.eq(string.find(deadTb, "priv_dead_co", 1, true), nil)

			-- Same-sandbox chunks still inspect each other normally (Luau 0.748 parity)
			local shared = Ouro.sandbox({ preset = "trusted", globals = { SHARED = 77 } })
			local helper = assert(shared:load(
				[[
			return function()
				return getfenv(2).SHARED, debug.info(2, "s")
			end
		]],
				{ name = "=same_helper" }
			))()
			shared:set("helper", helper)
			local callerFn = assert(shared:load([[return helper()]], { name = "=same_caller" }))
			local sharedVal, callerSrc = callerFn()
			sert.eq(sharedVal, 77)
			sert.eq(callerSrc, "same_caller")
		end
	)

	test("rejects metatable-tainted ProtoModules without triggering metamethods", function()
		local Ouro = require("../")
		local triggered = 0
		local trapMt = {
			__index = function()
				triggered += 1
				error("metamethod_triggered")
			end,
		}
		local validMod = assert(Ouro.Compiler.compileProto("local x = { a = 1 }; return x.a"))
		local function clonePlain(t: any): any
			local out: { [any]: any } = {}
			for k, v in t do
				out[k] = if type(v) == "table" then clonePlain(v) else v
			end
			return out
		end

		local taintedCases: { any } = {
			setmetatable({}, trapMt),
		}
		-- Tainted protos entry
		local mProto = clonePlain(validMod)
		mProto.protos[1] = setmetatable({}, trapMt)
		table.insert(taintedCases, mProto)
		-- Tainted strings table
		local mStrings = clonePlain(validMod)
		mStrings.strings = setmetatable({}, trapMt)
		table.insert(taintedCases, mStrings)
		-- Tainted userdataTypes table
		local mUd = clonePlain(validMod)
		mUd.userdataTypes = setmetatable({}, trapMt)
		table.insert(taintedCases, mUd)
		-- Tainted code / kTypes / kValues / locvars / upvalues
		local mCode = clonePlain(validMod)
		mCode.protos[1].code = setmetatable({}, trapMt)
		table.insert(taintedCases, mCode)
		local mKTypes = clonePlain(validMod)
		mKTypes.protos[1].kTypes = setmetatable({}, trapMt)
		table.insert(taintedCases, mKTypes)
		local mLocvars = clonePlain(validMod)
		mLocvars.protos[1].locvars = setmetatable({}, trapMt)
		table.insert(taintedCases, mLocvars)
		local mLocEntry = clonePlain(validMod)
		mLocEntry.protos[1].locvars = { setmetatable({}, trapMt) }
		table.insert(taintedCases, mLocEntry)
		local mUpvals = clonePlain(validMod)
		mUpvals.protos[1].upvalues = setmetatable({}, trapMt)
		table.insert(taintedCases, mUpvals)
		-- Tainted table constant inside kValues
		local mConst = clonePlain(validMod)
		for idx, kt in mConst.protos[1].kTypes do
			if
				kt == Ouro.Bytecode.Tags.LBC_CONSTANT_TABLE
				or kt == Ouro.Bytecode.Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS
			then
				mConst.protos[1].kValues[idx] = setmetatable({}, trapMt)
			end
		end
		table.insert(taintedCases, mConst)

		for idx, badMod in taintedCases do
			local okSer, errSer = Ouro.Bytecode.serialize(badMod)
			sert.eq(okSer, nil, "serialize case " .. tostring(idx))
			expect(type(errSer) == "string", "serialize err case " .. tostring(idx))

			local okDis, errDis = Ouro.Bytecode.disassemble(badMod, {
				flags = bit32.bor(
					Ouro.Bytecode.DumpFlags.Code,
					Ouro.Bytecode.DumpFlags.Locals,
					Ouro.Bytecode.DumpFlags.Lines,
					Ouro.Bytecode.DumpFlags.Types
				),
			})
			sert.eq(okDis, nil, "disassemble case " .. tostring(idx))
			expect(type(errDis) == "string", "disassemble err case " .. tostring(idx))

			if idx == 1 or idx == 2 or idx == 5 or idx == 6 or idx == 9 or idx == 10 then
				local okVer, errVer = Ouro.Bytecode.verify(badMod)
				sert.eq(okVer, false, "verify case " .. tostring(idx))
				expect(type(errVer) == "string", "verify err case " .. tostring(idx))

				local fnLoad, errLoad = Ouro.VM.loadProto(badMod)
				sert.eq(fnLoad, nil, "loadProto case " .. tostring(idx))
				expect(type(errLoad) == "string", "loadProto err case " .. tostring(idx))
			end
		end
		sert.eq(triggered, 0)
	end)

	test("prevents memory-limit bypasses and pcall/xpcall/coroutine budget-abort swallowing", function()
		local Ouro = require("../")
		local memLimits: Ouro.ResourceLimits = { maxStringLength = 4096, maxMemoryBytes = 8192 }

		-- string.upper / lower / reverse / sub / unpack + newproxy + coroutine.create/wrap charge maxMemoryBytes
		local memBombs = {
			[[local s = string.rep("a", 2000); local last; for i = 1, 20 do last = string.upper(s) end; return #last]],
			[[local s = string.rep("A", 2000); local last; for i = 1, 20 do last = string.lower(s) end; return #last]],
			[[local s = string.rep("a", 2000); local last; for i = 1, 20 do last = string.reverse(s) end; return #last]],
			[[local s = string.rep("a", 2000); local last; for i = 1, 20 do last = string.sub(s, 1, 1500) end; return #last]],
			[[local s = string.rep("a", 1000); local last; for i = 1, 20 do last = string.unpack("c1000", s) end; return #last]],
			[[local t = {}; for i = 1, 200 do t[i] = newproxy(true) end; return #t]],
			[[local t = {}; for i = 1, 80 do t[i] = coroutine.create(function() end) end; return #t]],
			[[local t = {}; for i = 1, 80 do t[i] = coroutine.wrap(function() end) end; return #t]],
		}
		for idx, src in memBombs do
			local ok, err = Ouro.run(src, { instructionLimit = false, timeout = false, resourceLimits = memLimits })
			sert.eq(ok, false, "memBomb #" .. tostring(idx))
			expect(string.find(tostring(err), "memory limit exceeded", 1, true) ~= nil, tostring(err))
		end

		-- pcall / xpcall / coroutine.resume / coroutine.wrap cannot swallow memory limit or instruction limit aborts
		local swallowCases = {
			{
				src = [[
					local ok, err = pcall(function()
						local t = {}
						for i = 1, 2000 do t[i] = string.rep("x", 500) end
					end)
					return "SWALLOWED", ok, err
				]],
				opts = { instructionLimit = false, timeout = false, resourceLimits = memLimits },
				expectErr = "memory limit exceeded",
			},
			{
				src = [[
					local ok, err = xpcall(function()
						local t = {}
						for i = 1, 2000 do t[i] = string.rep("x", 500) end
					end, function(e) return "caught:" .. tostring(e) end)
					return "SWALLOWED", ok, err
				]],
				opts = { instructionLimit = false, timeout = false, resourceLimits = memLimits },
				expectErr = "memory limit exceeded",
			},
			{
				src = [[
					local co = coroutine.create(function()
						local t = {}
						for i = 1, 2000 do t[i] = string.rep("x", 500) end
					end)
					local ok, err = coroutine.resume(co)
					return "SWALLOWED", ok, err
				]],
				opts = { instructionLimit = false, timeout = false, resourceLimits = memLimits },
				expectErr = "memory limit exceeded",
			},
			{
				src = [[
					local co = coroutine.create(function()
						while true do end
					end)
					local ok, err = coroutine.resume(co)
					return "SWALLOWED", ok, err
				]],
				opts = { instructionLimit = 5000, timeout = false },
				expectErr = "instruction limit exceeded",
			},
			{
				src = [[
					local w = coroutine.wrap(function()
						while true do end
					end)
					local ok, err = pcall(w)
					return "SWALLOWED", ok, err
				]],
				opts = { instructionLimit = 5000, timeout = false },
				expectErr = "instruction limit exceeded",
			},
		}
		for idx, tc in swallowCases do
			local ok, err = Ouro.run(tc.src, tc.opts :: any)
			sert.eq(ok, false, "swallow #" .. tostring(idx))
			expect(string.find(tostring(err), tc.expectErr, 1, true) ~= nil, tostring(err))
		end

		-- Outer sandbox CAN catch inner sandbox budget aborts cleanly via pcall/coroutine.resume
		local outer = Ouro.sandbox({ preset = "trusted" })
		local innerFn = assert(Ouro.sandbox({ instructionLimit = 1000 }):load([[while true do end]]))
		outer:set("innerFn", innerFn)
		local okOuter, caughtOk, caughtErr = outer:run([[
			local ok, err = pcall(innerFn)
			return ok, err
		]])
		sert.eq(okOuter, true)
		sert.eq(caughtOk, false)
		expect(string.find(tostring(caughtErr), "instruction limit exceeded", 1, true) ~= nil, tostring(caughtErr))
	end)

	test("enforces Sandbox presets, fork overrides, directive policy, and guarded metamethods/stdlib", function()
		local Ouro = require("../")

		-- Default 0-arg Ouro.sandbox() and fork variants
		local defaultSb = Ouro.sandbox()
		sert.eq(defaultSb.preset, "balanced")
		sert.eq(defaultSb.allowDirectives, false)
		local okDef, defVal = defaultSb:run("return 6 * 7")
		sert.eq(okDef, true)
		sert.eq(defVal, 42)

		local plainFork = defaultSb:fork()
		local okPF, pfVal = plainFork:run("return 10 + 5")
		sert.eq(okPF, true)
		sert.eq(pfVal, 15)

		local roFork = defaultSb:fork({
			preset = "strict",
			readOnly = true,
			libraries = { "base", "math", "string", "table" },
			compile = { optimizationLevel = 2 },
			instructionLimit = false,
			callLimit = false,
			timeout = false,
			resourceLimits = false,
		})
		sert.eq(roFork.readOnly, true)
		sert.eq(roFork.preset, "strict")
		local okRoWrite = roFork:run("x = 1")
		sert.eq(okRoWrite, false)

		-- Binary bytecode rejected by default text mode in Ouro.run
		local bc = assert(Ouro.compile("return 99"))
		local okBinText = Ouro.run(bc)
		sert.eq(okBinText, false)
		local okBinExplicit, binVal = Ouro.run(bc, { mode = "binary" })
		sert.eq(okBinExplicit, true)
		sert.eq(binVal, 99)

		-- Guarded VM metamethod arithmetic, comparisons, concat, index, call under instructionLimit + resourceLimits
		local okMeta, metaOut = Ouro.run(
			[[
			local mt = {}
			local function mk(v) return setmetatable({ v = v }, mt) end
			mt.__add = function(a, b) return mk((type(a) == "table" and a.v or a) + (type(b) == "table" and b.v or b)) end
			mt.__sub = function(a, b) return mk((type(a) == "table" and a.v or a) - (type(b) == "table" and b.v or b)) end
			mt.__mul = function(a, b) return mk((type(a) == "table" and a.v or a) * (type(b) == "table" and b.v or b)) end
			mt.__div = function(a, b) return mk((type(a) == "table" and a.v or a) / (type(b) == "table" and b.v or b)) end
			mt.__idiv = function(a, b) return mk((type(a) == "table" and a.v or a) // (type(b) == "table" and b.v or b)) end
			mt.__mod = function(a, b) return mk((type(a) == "table" and a.v or a) % (type(b) == "table" and b.v or b)) end
			mt.__pow = function(a, b) return mk((type(a) == "table" and a.v or a) ^ (type(b) == "table" and b.v or b)) end
			mt.__unm = function(a) return mk(-a.v) end
			mt.__len = function(a) return a.v * 10 end
			mt.__eq = function(a, b) return a.v == b.v end
			mt.__lt = function(a, b) return a.v < b.v end
			mt.__le = function(a, b) return a.v <= b.v end
			mt.__concat = function(a, b) return tostring(type(a) == "table" and a.v or a) .. ":" .. tostring(type(b) == "table" and b.v or b) end
			mt.__call = function(self, x) return self.v + x end
			mt.__index = function(self, k) if k == "dbl" then return self.v * 2 end return nil end
			mt.__newindex = function(self, k, val) rawset(self, k, val) end

			local a, b = mk(10), mk(3)
			local r1 = ((a + b) - 2) * 3
			local r2 = ((a - 1) / 3) + (a // 3) + (a % 3) + (b ^ 2) + (b ^ 0.5)
			local r3 = (a / b) + (a // b) + (a % b) + (a ^ b)
			local neg = -a
			local ln = #a
			local cmp = (b < a) and (b <= a) and not (a < b) and not (a <= b) and (a == mk(10))
			a.extra = 5
			return r1.v + math.floor(r2.v) + math.floor(r3.v) + neg.v + ln + (cmp and 1 or 0) + a.dbl + a.extra + a(4) + #(a .. b)
		]],
			{ instructionLimit = 100_000 }
		)
		sert.eq(okMeta, true, tostring(metaOut))
		expect(type(metaOut) == "number", tostring(metaOut))

		-- Resource-limited string.pack, string.format, utf8.nfd/nfc, buffer, os.date, and PatternMatch edge cases
		local okStd, stdOut = Ouro.run(
			[[
			local p = string.pack("!4 < b B h H f d l L i2 c2 z s2 Xb Xh Xf Xl Xd Xi2 Xs2", 1, 2, 3, 4, 1.5, 2.5, 5, 6, 7, "ab", "cd", "ef")
			local fmt = string.format("%* %q %c %o %x %.2f %.2g", 123, "a\"b\\c\n\r\0", 65, 8, 255, 1.25, 1.25)
			local buf = buffer.fromstring("hello")
			local b2 = buffer.create(4)
			local rs = buffer.readstring(buf, 0, 5)
			local bs = buffer.tostring(buf)
			local big = string.rep("e\u{0301}a", 300)
			local normOk = true
			if utf8.nfcnormalize and utf8.nfdnormalize then
				local nfc = utf8.nfcnormalize(big)
				local nfd = utf8.nfdnormalize(nfc)
				normOk = #nfc > 0 and #nfd > 0
			end
			local d = os.date("!%Y-%m-%d %H:%M:%S %c %A %B", 0)
			local patOk = string.match("Ab1x! " .. string.char(9, 1, 0), "%u%l%d%w%p%s%s%c%z") ~= nil
			local compOk = string.match("1a", "%A%D") == "1a"
			local rangeOk = string.match("b9", "[a-c][0-9]") == "b9"
			return #p > 0 and #fmt > 0 and rs == "hello" and bs == "hello" and buffer.len(b2) == 4 and normOk and #d > 0 and patOk and compOk and rangeOk
		]],
			{ resourceLimits = { maxStringLength = 4096, maxBufferSize = 1024, maxMemoryBytes = 131_072 } }
		)
		sert.eq(okStd, true, tostring(stdOut))
		sert.eq(stdOut, true)

		-- PatternMatch malformed pattern errors
		local badPats = {
			[[return string.find("abc", "(abc")]],
			[[return string.find("abc", "(a))")]],
			[[return string.find("abc", "%1")]],
			[[return string.find("abc", "%b")]],
			[[return string.find("abc", "%f")]],
			[[return string.find("abc", "[abc")]],
			[[return string.find("abc", "abc%")]],
			[[return string.gsub("abc", "(a)", "%2")]],
		}
		for _, patSrc in badPats do
			local okP = Ouro.run(patSrc)
			sert.eq(okP, false, "bad pattern should fail: " .. patSrc)
		end

		-- utf8.nfdnormalize chunked limit enforcement (when available on host runtime)
		if (utf8 :: any).nfdnormalize ~= nil then
			local okUtf8Lim, errUtf8Lim = Ouro.run(
				[[
			return utf8.nfdnormalize(string.rep("\u{00E9}", 400))
		]],
				{ resourceLimits = { maxStringLength = 600 } }
			)
			sert.eq(okUtf8Lim, false)
			expect(
				string.find(tostring(errUtf8Lim), "string length limit exceeded", 1, true) ~= nil,
				tostring(errUtf8Lim)
			)
		end
	end)

	test("verifies guarded VM dispatch slow paths, cross-context calls, and Sandbox option validation", function()
		local Ouro = require("../")

		-- 1. Guarded pcall + error fast path across 1-res, 2-res, 3+-res, multret, numeric & length-capped errors
		local okPc, pcRes = Ouro.run(
			[[
			local ok1 = pcall(function() error("e1") end)
			local ok2, e2 = pcall(function() error("e2") end)
			local ok3, e3, extra = pcall(function() error(99) end)
			local function mult()
				return pcall(function() error("e4", 1) end)
			end
			local ok4, e4 = mult()
			local ok0, e0 = pcall(function() error("raw", 0) end)
			local okTbl, eTbl = pcall(function() error({ tag = 7 }) end)
			return not ok1 and not ok2 and string.find(e2, "e2", 1, true) ~= nil
				and not ok3 and string.find(e3, "99", 1, true) ~= nil and extra == nil
				and not ok4 and string.find(e4, "e4", 1, true) ~= nil
				and not ok0 and e0 == "raw"
				and not okTbl and eTbl.tag == 7
		]],
			{ instructionLimit = 100_000, resourceLimits = { maxStringLength = 512, maxMemoryBytes = 1_048_576 } }
		)
		sert.eq(okPc, true, tostring(pcRes))
		sert.eq(pcRes, true)

		-- Guarded error() exceeding maxStringLength inside pcall
		local okBigErr, bigErr = Ouro.run(
			[[
			local s = string.rep("x", 100)
			local ok, e = pcall(function() error(s) end)
			return ok, e
		]],
			{ instructionLimit = 100_000, resourceLimits = { maxStringLength = 105 } }
		)
		sert.eq(okBigErr, true, tostring(bigErr))

		-- 2. Guarded table / namecall / gettable / settable / gettablen / settablen slow & metatable paths
		local okTbl, tblRes = Ouro.run(
			[[
			local mt = {
				__index = function(self, k)
					if k == "mul" then
						return function(s, v) return s.base * v end
					elseif k == "fn" then
						return function(v) return v + 10 end
					elseif k == 1 then
						return 111
					elseif k == "dyn" then
						return 222
					end
					return nil
				end,
				__newindex = function(self, k, v)
					rawset(self, "_set_" .. tostring(k), v)
				end,
				__add = function(a, b) return a.base + b.base end,
				__sub = function(a, b) return a.base - b.base end,
				__mul = function(a, b) return a.base * b.base end,
				__div = function(a, b) return a.base / b.base end,
				__mod = function(a, b) return a.base % b.base end,
				__pow = function(a, b) return a.base ^ b.base end,
				__idiv = function(a, b) return a.base // b.base end,
				__lt = function(a, b) return a.base < b.base end,
				__le = function(a, b) return a.base <= b.base end,
				__eq = function(a, b) return a.base == b.base end,
			}
			local a = setmetatable({ base = 6 }, mt)
			local b = setmetatable({ base = 2 }, mt)
			local plain = {}
			local dynKey = "dyn"
			local idx1 = 1
			local missN = plain[1]
			local missK = plain[dynKey]
			local okMissCall = pcall(function() plain:nope() end)
			local okMissFn = pcall(function() plain.nope() end)
			a[1] = 55
			a[dynKey] = 66
			a.extra = 77
			return a:mul(7) == 42
				and a.fn(5) == 15
				and a[1] == 111
				and a[idx1] == 111
				and a[dynKey] == 222
				and missN == nil and missK == nil
				and not okMissCall and not okMissFn
				and a._set_1 == 55 and a._set_dyn == 66 and a._set_extra == 77
				and (a + b) == 8 and (a - b) == 4 and (a * b) == 12
				and (a / b) == 3 and (a % b) == 0 and (a ^ b) == 36 and (a // b) == 3
				and (b < a) and (b <= a) and not (a == b)
		]],
			{ instructionLimit = 100_000, resourceLimits = false }
		)
		sert.eq(okTbl, true, tostring(tblRes))
		sert.eq(tblRes, true)

		-- Same guarded table/namecall paths WITH maxMemoryBytes enabled
		local okTblMem, tblMemRes = Ouro.run(
			[[
			local t = { 10, 20 }
			local k = 3
			t[1] = 11
			t[k] = 30
			t.name = "ok"
			return t[1] + t[2] + t[3] == 61 and t.name == "ok" and ("abc"):upper() == "ABC"
		]],
			{ instructionLimit = 100_000, resourceLimits = { maxMemoryBytes = 1_048_576 } }
		)
		sert.eq(okTblMem, true, tostring(tblMemRes))
		sert.eq(tblMemRes, true)

		-- 3. Guarded cross-context calls (callLimit overflow + interrupted callee + interrupted caller)
		local calleeSb = Ouro.sandbox({ instructionLimit = 50_000, callLimit = 4 })
		local calleeRec = assert(calleeSb:load([[
			local function rec(n)
				if n <= 0 then return 1 end
				return rec(n - 1)
			end
			return rec
		]]))()
		local callerSb =
			Ouro.sandbox({ instructionLimit = 50_000, callLimit = 10, globals = { calleeRec = calleeRec } })
		local okCross, crossErr = callerSb:run([[return calleeRec(10)]])
		sert.eq(okCross, false)
		expect(string.find(tostring(crossErr), "stack overflow", 1, true) ~= nil, tostring(crossErr))

		-- Interrupted callee invoked from guarded caller
		local trips = 0
		local stopCallee =
			assert(Ouro.load([[return function() local s = 0; for i = 1, 10 do s += i end; return s end]], {
				instructionLimit = 5000,
				interrupt = function()
					trips += 1
					return trips < 2
				end,
				interruptInterval = 1,
			}))
		local stopFn = stopCallee()
		local okTrip = pcall(stopFn)
		sert.eq(okTrip, false)
		local outerGuarded = Ouro.sandbox({ instructionLimit = 50_000, globals = { stopFn = stopFn } })
		local okStop, stopErr = outerGuarded:run([[return stopFn()]])
		sert.eq(okStop, false)
		expect(string.find(tostring(stopErr), "interrupted", 1, true) ~= nil, tostring(stopErr))

		-- 4. Sandbox validation errors, trusted + resourceLimits merge, readOnly + globals, fork variations, >12 globals fallback
		local function expectThrow(fn: () -> (), label: string)
			local ok = pcall(fn)
			sert.eq(ok, false, "expected throw: " .. label)
		end
		expectThrow(function()
			Ouro.sandbox({ preset = "bogus" } :: any)
		end, "bad preset")
		expectThrow(function()
			Ouro.sandbox({ unknownKey = 1 } :: any)
		end, "unknown key")
		expectThrow(function()
			Ouro.sandbox({ resourceLimits = "bad" } :: any)
		end, "bad rl type")
		expectThrow(function()
			Ouro.sandbox({ resourceLimits = { nope = 1 } } :: any)
		end, "bad rl key")
		expectThrow(function()
			Ouro.sandbox({ resourceLimits = { maxStringLength = -1 } })
		end, "neg rl")
		expectThrow(function()
			Ouro.sandbox({ interruptInterval = 0 })
		end, "zero interruptInterval")
		expectThrow(function()
			Ouro.sandbox({ interruptInterval = 1.5 })
		end, "float interruptInterval")
		expectThrow(function()
			Ouro.sandbox({ instructionLimit = -5 })
		end, "neg instructionLimit")
		expectThrow(function()
			Ouro.sandbox({ globals = 123 } :: any)
		end, "bad globals")
		expectThrow(function()
			Ouro.sandbox({ libraries = "math" } :: any)
		end, "bad libraries")
		expectThrow(function()
			Ouro.sandbox({ readOnly = "yes" } :: any)
		end, "bad readOnly")
		expectThrow(function()
			Ouro.sandbox({ onCall = 123 } :: any)
		end, "bad onCall")
		expectThrow(function()
			Ouro.run(123 :: any)
		end, "run non-chunk")
		expectThrow(function()
			Ouro.run(buffer.fromstring(""), { mode = "text" })
		end, "buffer in text mode")
		expectThrow(function()
			Ouro.run({} :: any, { mode = "text" })
		end, "table in text mode")
		expectThrow(function()
			Ouro.run("return 1", { decoder = 123 } :: any)
		end, "bad decoder")
		expectThrow(function()
			Ouro.run("return 1", { mode = "invalid" } :: any)
		end, "bad mode")
		expectThrow(function()
			Ouro.run("return 1", { name = 99 } :: any)
		end, "bad name")
		expectThrow(function()
			Ouro.run("return 1", { compile = "bad" } :: any)
		end, "bad compile")

		-- Trusted preset + custom resourceLimits (merges onto nil base)
		local okTrRl, trRlVal = Ouro.run([[return string.rep("a", 100)]], {
			preset = "trusted",
			resourceLimits = { maxStringLength = 10 },
		})
		sert.eq(okTrRl, false)
		expect(string.find(tostring(trRlVal), "string length limit exceeded", 1, true) ~= nil, tostring(trRlVal))

		-- readOnly + globals and custom libraries via Ouro.run
		local okRoGlob, roGlobVal = Ouro.run("return answer", { readOnly = true, globals = { answer = 42 } })
		sert.eq(okRoGlob, true)
		sert.eq(roGlobVal, 42)
		local okCustLib, custLibVal = Ouro.run("return math.abs(-7)", { libraries = { "base", "math" } })
		sert.eq(okCustLib, true)
		sert.eq(custLibVal, 7)

		-- Sandbox:fork changing preset, libraries, readOnly, compile, and >12 globals (computeSafeRootsMask fallback)
		local manyGlobals: { [string]: any } = {}
		for i = 1, 15 do
			manyGlobals["g" .. tostring(i)] = i
		end
		local baseSb = Ouro.sandbox({ globals = manyGlobals })
		local forkedRo = baseSb:fork({ preset = "strict", readOnly = true, compile = { optimizationLevel = 2 } })
		local okFork, forkVal = forkedRo:run("return g1 + g15")
		sert.eq(okFork, true, tostring(forkVal))
		sert.eq(forkVal, 16)
		expectThrow(function()
			forkedRo:set("x", 1)
		end, "set on readOnly")
		expectThrow(function()
			(baseSb.get :: any)({}, "g1")
		end, "bad receiver")
		expectThrow(function()
			baseSb:get(123 :: any)
		end, "bad get arg")
		expectThrow(function()
			baseSb:set(123 :: any, 1)
		end, "bad set arg")
		expectThrow(function()
			baseSb:compile("return 1", 123 :: any)
		end, "bad compile opts")

		-- math.random / math.randomseed validation in isolated env
		local okMathErr1 = Ouro.run([[return math.random(0)]])
		local okMathErr2 = Ouro.run([[return math.random(5, 2)]])
		local okMathErr3 = Ouro.run([[return math.random(1, 2, 3)]])
		local okMathErr4 = Ouro.run([[return math.random("nope")]])
		local okMathSeed, seedVal = Ouro.run([[math.randomseed(42); return math.random(1, 100)]])
		sert.eq(okMathErr1, false)
		sert.eq(okMathErr2, false)
		sert.eq(okMathErr3, false)
		sert.eq(okMathErr4, false)
		sert.eq(okMathSeed, true)
		expect(type(seedVal) == "number")

		-- Unfused VOP_NAMECALL & VOP_GETTABLEKS_CALL & VOP_GETTABLE under guarded onLine + resourceLimits
		local lineHits = 0
		local okUnfused, unfusedVal = Ouro.run(
			[[
			local mt = {
				__index = function(self, k)
					if k == "add" then
						return function(s, x) return s.n + x end
					elseif k == "fn" then
						return function(x) return x * 2 end
					elseif k == "k" then
						return 99
					end
					return nil
				end,
			}
			local direct = {
				n = 10,
				add = function(s, x) return s.n + x end,
				fn = function(x) return x + 1 end,
			}
			local meta = setmetatable({ n = 20 }, mt)
			local plain = {}
			local dyn = "k"
			local y = 5
			local r1 = direct:add(y + 1)
			local r2 = meta:add(y + 2)
			local r3 = ("hi"):upper()
			local r4 = direct.fn(y + 3)
			local r5 = meta.fn(y + 4)
			local r6 = meta[dyn]
			local r7 = plain[dyn]
			local okBadPlain = pcall(function() plain:missing(y + 1) end)
			local okBadFn = pcall(function() plain.missing(y + 1) end)
			local d1 = os.date("plain-text")
			local d2 = os.date("!%Y%%")
			local okBigDate = pcall(function() return os.date(string.rep("x", 80)) end)
			local okBigLit = pcall(function() return os.date(string.rep("x", 80) .. "%Y") end)
			local okPctLit = pcall(function() return os.date(string.rep("%%", 80)) end)
			return r1 == 16 and r2 == 27 and r3 == "HI" and r4 == 9 and r5 == 18
				and r6 == 99 and r7 == nil
				and not okBadPlain and not okBadFn
				and d1 == "plain-text" and type(d2) == "string"
				and not okBigDate and not okBigLit and not okPctLit
		]],
			{
				instructionLimit = 200_000,
				resourceLimits = { maxStringLength = 64, maxMemoryBytes = 1_048_576 },
				onLine = function()
					lineHits += 1
				end,
			}
		)
		sert.eq(okUnfused, true, tostring(unfusedVal))
		sert.eq(unfusedVal, true)
		expect(lineHits > 5)

		-- Guarded error() exceeding maxStringLength BEFORE formatting (triggers length error inside tryInVmPcallError)
		local bigHostStr = string.rep("z", 200)
		local okErrBig, innerOk, errBigMsg = Ouro.run(
			[[
			local ok, e = pcall(function() error(bigHostStr) end)
			return ok, e
		]],
			{
				globals = { bigHostStr = bigHostStr },
				instructionLimit = 50_000,
				resourceLimits = { maxStringLength = 50 },
			}
		)
		sert.eq(okErrBig, true)
		sert.eq(innerOk, false)
		expect(string.find(tostring(errBigMsg), "string length limit exceeded", 1, true) ~= nil, tostring(errBigMsg))
	end)

	sert.test(
		"guarded dispatch slow paths, fastcalls, pattern match, verifier, sandbox & runtime edge cases",
		function()
			local Ouro = require("../")
			local Opcodes = BytecodeDefs.Opcodes
			local Tags = BytecodeDefs.Tags
			local encodeABC = Helpers.encodeABC
			local encodeAD = Helpers.encodeAD
			local function expectThrow(fn: () -> (), label: string)
				local ok = pcall(fn)
				sert.eq(ok, false, "expected throw: " .. label)
			end

			-- 1) Guarded dispatch (no debug hooks -> uses DispatchGuarded.luau directly!)
			local setGlobalHits = 0
			local okGuarded, guardedVal = Ouro.run(
				[[
			local mt = {
				__index = function(self, k)
					if k == "add" then
						return function(s, x) return s.n + x end
					elseif k == "fn" then
						return function(x) return x * 2 end
					elseif k == "k" then
						return 99
					end
					return nil
				end,
			}
			local direct = {
				n = 10,
				add = function(s, x) return s.n + x end,
				fn = function(x) return x + 1 end,
				strRep = string.rep,
			}
			local meta = setmetatable({ n = 20 }, mt)
			local plain = {}
			local dyn = "k"
			local y = 5
			-- Unfused VOP_NAMECALL (argument eval separates NAMECALL and CALL)
			local r1 = direct:add(y + 1)
			local r2 = meta:add(y + 2)
			local r3 = ("hi"):upper()
			local r3b = ("abc"):sub(1, y - 3)
			-- VOP_GETTABLEKS_CALL (fused: plain, host-wrapped, metatable) & unfused
			local r4 = direct.fn(y)
			local r4b = direct.strRep("a", 3)
			local r5 = meta.fn(y)
			local r5b = direct.fn(y + 3)
			-- VOP_GETTABLE / VOP_GETTABLEKS slow paths
			local r6 = meta[dyn]
			local r6b = meta.k
			local r7 = plain[dyn]
			local r7b = plain.missingKey
			-- Global mutation & host wrapper detection in guarded VM (SETGLOBAL + SETTABLEKS on curEnv & other tracked env)
			G_MUT = 123
			G_WRAP = string.rep
			local r8 = G_WRAP("z", 2)
			local env = getfenv(1)
			env.math = env.math
			env.G_ENV_WRAP = string.rep
			env["G_ENV_KEY"] = 5
			if otherEnv ~= nil then
				otherEnv.math = otherEnv.math
			end
			-- Open upvalue closed on return + 0-return call assigned to local
			local function makeGetter()
				local captured = 41
				return function() return captured + 1 end
			end
			local function retNone() end
			local emptyRes = retNone()
			local r9 = makeGetter()()
			-- Missing method / function error paths
			local okBadPlain = pcall(function() plain:missing(y + 1) end)
			local okBadFn = pcall(function() plain.missing(y + 1) end)
			local okBadMeta = pcall(function() meta:missing(y + 1) end)
			-- Fastcalls under guarded VM (O2!) & resourceLimits: ipairs, table.insert, rawget/rawset, table.clear, set/getmetatable, select, tonumber
			local items = { { a = 1 }, string.upper }
			local ipCount = 0
			for i, v in ipairs(items) do
				ipCount += i
				if i == 2 then
					assert(v("ok") == "OK")
				end
			end
			local ins = { 1 }
			table.insert(ins, 2)
			local clrTbl = { a = 1 }
			table.clear(clrTbl)
			local frozenTbl = table.freeze({ 1 })
			local okFrozenIns = pcall(function() table.insert(frozenTbl, 2) end)
			local rg = rawget(direct, "strRep")
			assert(rg("q", 2) == "qq")
			rawset(env, "G_RAW", 7)
			local lockedTbl = setmetatable({}, { __metatable = "locked" })
			local lockedMt = getmetatable(lockedTbl)
			local unlockedTbl = setmetatable({}, { __index = { z = 3 } })
			setmetatable(unlockedTbl, nil)
			local function varTest(...)
				return select("#", ...), select(2, ...)
			end
			local sc, s2 = varTest("a", "b", "c")
			local tn = tonumber("42")
			local okBadBuf = pcall(function()
				local b = buffer.create(4)
				buffer.writeu8(b, 99, 1)
			end)
			-- PatternMatch edge cases under resourceLimits
			local pPlain1 = string.match("hello world", "world")
			local pPlain2 = string.match("hello", "zzz")
			local pInitNeg = string.match("hello", "he", -100)
			local pInitFar = string.match("hello", "he", 100)
			local gPlainCount = 0
			for m in string.gmatch("ab ab ab", "ab") do
				gPlainCount += #m
			end
			local emptyCap = string.match("abc", "()b")
			local endMatch = string.match("abc", "c$")
			local endMiss = string.match("abc", "b$")
			local balMatch = string.match("a(b(c)d)e", "%b()")
			local frontMatch = string.match("abc 123", "%f[%d]%d+")
			local clsMatch = string.match("0xAF!_", "%x+%p+_")
			local gsEmpty, gsEmptyN = string.gsub("", "a", "b")
			local gsNum = string.gsub("a", "a", function() return 7 end)
			local okPatBad1 = pcall(function() string.find(true :: any, "a") end)
			local okPatBad2 = pcall(function() string.find("a", "a", "bad" :: any) end)
			local okPatBad3 = pcall(function() string.gsub("a", "a", true :: any) end)
			local okPatBad4 = pcall(function() string.gsub("a", "a", "%z") end)
			local okPatBad5 = pcall(function() string.gsub("a", "a", function() return true end) end)
			local manyCaps = string.rep("(a)", 35)
			local okTooManyCaps = pcall(function() string.match(string.rep("a", 35), manyCaps) end)
			local deepPat = string.rep("(", 205) .. "a" .. string.rep(")", 205)
			local okTooComplex = pcall(function() string.match("a", deepPat) end)
			-- RuntimeEnv edge cases: math.random huge interval, table.move/sort, coroutine.close/isyieldable,
			-- error bad level, debug.traceback coercion & length limit, string.pack c4, os.date trailing %
			local okBigRand = pcall(function() math.random(-3000000000, 3000000000) end)
			local tm1 = { 1, 2, 3 }
			table.move(tm1, 1, 2, 2)
			local tm2 = {}
			table.move(tm1, 1, 3, 1, tm2)
			local ts = { 3, 1, 2 }
			table.sort(ts)
			local co = coroutine.create(function() coroutine.yield(1) end)
			coroutine.resume(co)
			local coYieldable = coroutine.isyieldable(co)
			local coClosed = coroutine.close(co)
			local okErrBadLvl = pcall(function() error("x", "bad" :: any) end)
			local tbNum = debug.traceback(123 :: any, "1" :: any)
			local okTbBig = pcall(function() debug.traceback(string.rep("a", 500), 1) end)
			local pkC = string.pack("c4", "abcd")
			local dtTrail = os.date("abc%")
			assert(r1 == 16 and r2 == 27 and r3 == "HI" and r3b == "ab", "r1-r3b")
			assert(r4 == 6 and r4b == "aaa" and r5 == 10 and r5b == 9, "r4-r5")
			assert(r6 == 99 and r6b == 99 and r7 == nil and r7b == nil, "r6-r7b")
			assert(r8 == "zz" and emptyRes == nil and r9 == 42, "r8-r9")
			assert(not okBadPlain and not okBadFn and not okBadMeta, "badCalls")
			assert(ipCount == 3 and #ins == 2 and not okFrozenIns, "fastcalls1")
			assert(G_RAW == 7 and lockedMt == "locked", "fastcalls2")
			assert(sc == 3 and s2 == "b" and tn == 42 and not okBadBuf, "fastcalls3")
			assert(pPlain1 == "world" and pPlain2 == nil and pInitNeg == "he" and pInitFar == nil, "pat1")
			assert(gPlainCount == 6 and emptyCap == 2 and endMatch == "c" and endMiss == nil, "pat2")
			assert(balMatch == "(b(c)d)" and frontMatch == "123" and clsMatch == "AF!_", "pat3")
			assert(gsEmpty == "" and gsEmptyN == 0 and gsNum == "7", "pat4")
			assert(not okPatBad1 and not okPatBad2 and not okPatBad3 and not okPatBad4 and not okPatBad5, "patBad")
			assert(not okTooManyCaps and not okTooComplex, "patLimits")
			assert(not okBigRand and tm2[1] == 1 and ts[1] == 1 and ts[3] == 3, "mathTable")
			assert(type(coYieldable) == "boolean" and coClosed == true, "co")
			assert(not okErrBadLvl and type(tbNum) == "string" and not okTbBig, "errTb")
			assert(pkC == "abcd" and dtTrail == "abc%", "packDate")
			return true
		]],
				{
					preset = "trusted",
					compile = { optimizationLevel = 2 },
					globals = { otherEnv = Ouro.VM.createEnvironment() },
					instructionLimit = 500_000,
					resourceLimits = {
						maxStringLength = 512,
						maxTableSize = 64,
						maxBufferSize = 64,
						maxMemoryBytes = 1_048_576,
					},
					setGlobal = function(k, v, env)
						setGlobalHits += 1
						env[k] = v
					end,
				}
			)
			sert.eq(okGuarded, true, tostring(guardedVal))
			sert.eq(guardedVal, true)
			expect(setGlobalHits >= 2)

			-- Guarded VM: fast table.insert / rawget / rawset / table.clear / setmetatable / select / tonumber at O2 without resourceLimits
			local okInsFast, insFastVal = Ouro.run(
				[[
			local t = {}
			for i = 1, 5 do
				table.insert(t, i)
			end
			local e = getfenv(1)
			rawset(e, "math", e.math)
			local okSetEnvMt = pcall(function() setmetatable(e, nil) end)
			local ut = setmetatable({}, {})
			setmetatable(ut, nil)
			table.clear(t)
			local locked = setmetatable({}, { __metatable = "L" })
			local lm = getmetatable(locked)
			local okLocked = pcall(function() setmetatable(locked, {}) end)
			local function sel(...)
				return select("#", ...), select(2, ...)
			end
			local a, b = sel("x", "y", "z")
			local n = tonumber("77")
			return #t == 0 and not okSetEnvMt and lm == "L" and not okLocked and a == 3 and b == "y" and n == 77
		]],
				{
					preset = "trusted",
					compile = { optimizationLevel = 2 },
					instructionLimit = 50_000,
					resourceLimits = false,
				}
			)
			sert.eq(okInsFast, true, tostring(insFastVal))
			sert.eq(insFastVal, true)

			-- Pure safe-env O2 fastcalls (NO getfenv/setfenv so compiler emits LOP_FASTCALL*!)
			local okFastO2, fastO2Val = Ouro.run(
				[[
				local t = {}
				for i = 1, 5 do
					table.insert(t, i)
				end
				local frozen = table.freeze({ 1 })
				local okFrz = pcall(function() table.insert(frozen, 2) end)
				local mtTbl = setmetatable({}, {})
				table.insert(mtTbl, 10)
				local direct = { fn = string.upper }
				local r1 = rawget(direct, "fn")
				rawset(direct, "k", 9)
				table.clear(t)
				local locked = setmetatable({}, { __metatable = "L" })
				local lm = getmetatable(locked)
				local okLocked = pcall(function() setmetatable(locked, {}) end)
				local unlocked = setmetatable({}, { __index = { z = 1 } })
				setmetatable(unlocked, nil)
				local function sel(...)
					return select("#", ...), select(2, ...)
				end
				local sc, s2 = sel("a", "b", "c")
				local tn = tonumber("123")
				local b = buffer.create(16)
				local okBadRd = pcall(function() buffer.readu8(b, 99) end)
				local okBadWr = pcall(function() buffer.writeu8(b, 99, 1) end)
				local v = vector.create(1, 2, 3)
				local vl = vector.magnitude(v)
				local vn = vector.normalize(v)
				return #t == 0 and not okFrz and mtTbl[1] == 10 and r1("hi") == "HI"
					and direct.k == 9 and lm == "L" and not okLocked
					and sc == 3 and s2 == "b" and tn == 123 and not okBadRd and not okBadWr
					and vl > 3 and vn.x > 0
			]],
				{
					preset = "trusted",
					compile = { optimizationLevel = 2 },
					instructionLimit = 50_000,
					resourceLimits = false,
				}
			)
			sert.eq(okFastO2, true, tostring(fastO2Val))
			sert.eq(fastO2Val, true)

			-- Same safe-env O2 fastcalls WITH resourceLimits (hits inext wrapping, table.insert RL fallback, rawget RL wrapping)
			-- plus fused VOP_GETTABLEKS_CALL, unfused VOP_NAMECALL (via multret arg), VOP_GETTABLE & VOP_GETTABLEN slow paths
			local okFastRl, fastRlVal = Ouro.run(
				[[
				local items = { { x = 1 }, string.upper }
				local nxt, tbl, idx = ipairs(items)
				local i1, v1 = nxt(tbl, idx)
				local i2, v2 = nxt(tbl, i1)
				local i3 = nxt(tbl, i2)
				assert(i1 == 1 and v1.x == 1 and i2 == 2 and v2("ok") == "OK" and i3 == nil)
				local t = {}
				table.insert(t, 1)
				local direct = {
					n = 10,
					fn = string.upper,
					zero = function() return 7 end,
					add = function(s, a, b) return s.n + a + b end,
					strRep = string.rep,
				}
				local f = rawget(direct, "fn")
				local mt = {
					__index = function(self, k)
						if k == "zero" then return function() return 8 end end
						if k == "add" then return function(s, a, b) return s.n + a + b end end
						if k == 1 then return 77 end
						if k == "dyn" then return 88 end
						return nil
					end,
				}
				local meta = setmetatable({ n = 20 }, mt)
				local plain = {}
				local function pair(x) return x, x + 1 end
				-- VOP_GETTABLEKS_CALL (0-arg fused, host-wrapped, metatable)
				local z1 = direct.zero()
				local z2 = meta.zero()
				local z3 = direct.strRep("a", 2)
				-- Unfused VOP_NAMECALL (multret call arg executes between NAMECALL and CALL)
				local u1 = direct:add(pair(2))
				local u2 = meta:add(pair(3))
				local u3 = ("hi"):sub(pair(1))
				local okMissNc = pcall(function() plain:missing(pair(1)) end)
				-- Dynamic VOP_GETTABLE (parameter prevents O2 folding) & VOP_GETTABLEN slow paths
				local function dynIdx(o, k) return o[k] end
				local d1 = dynIdx(meta, "dyn")
				local d2 = dynIdx(plain, "dyn")
				local d3 = meta[1]
				-- VOP_CONCAT exceeding maxStringLength in guarded VM
				local okBigCat = pcall(function()
					local a = string.rep("x", 40)
					return a .. a
				end)
				return t[1] == 1 and f("ab") == "AB"
					and z1 == 7 and z2 == 8 and z3 == "aa"
					and u1 == 15 and u2 == 27 and u3 == "hi" and not okMissNc
					and d1 == 88 and d2 == nil and d3 == 77 and not okBigCat
			]],
				{
					preset = "trusted",
					compile = { optimizationLevel = 2 },
					instructionLimit = 50_000,
					resourceLimits = { maxTableSize = 32, maxStringLength = 64, maxMemoryBytes = 1_048_576 },
				}
			)
			sert.eq(okFastRl, true, tostring(fastRlVal))
			sert.eq(fastRlVal, true)

			-- Cross-context callLimit overflow (calleeCtx.callLimit and callerCtx.callLimit)
			local calleeSb = Ouro.sandbox({ callLimit = 3, instructionLimit = 50_000 })
			local okRec, recFn = calleeSb:run([[
			local function rec(n)
				if n <= 0 then return 0 end
				return rec(n - 1) + 1
			end
			return rec
		]])
			sert.eq(okRec, true)
			local okCrossCall, crossCallErr = Ouro.run([[return rec(10)]], {
				globals = { rec = recFn },
				callLimit = 20,
				instructionLimit = 50_000,
			})
			sert.eq(okCrossCall, false)
			expect(string.find(tostring(crossCallErr), "stack overflow", 1, true) ~= nil, tostring(crossCallErr))

			-- Guarded VM string indexing blocked when "string" omitted from libraries
			local okNoStrIdx, noStrIdxErr = Ouro.run(
				[[
			local s = "abc"
			return s.upper
		]],
				{
					libraries = { "math" },
					instructionLimit = 10_000,
				}
			)
			sert.eq(okNoStrIdx, false)
			expect(string.find(tostring(noStrIdxErr), "attempt to index string", 1, true) ~= nil, tostring(noStrIdxErr))

			-- 2) Filtered host readOnly proxy (inheritHost = true, readOnly = true + libraries allowlist)
			local okRoProxy, roProxyVal = Ouro.run(
				[[
			local t = { 10, 20 }
			local k, v = next(t)
			local pSum = 0
			for _, x in pairs(t) do pSum += x end
			local rg = rawget(t, 1)
			rawset(t, 3, 30)
			local mt = getmetatable(setmetatable({}, { __metatable = "m" }))
			local okErr = pcall(function() error("e") end)
			local okXp, xpRes = xpcall(function() error("x") end, function() return "handled" end)
			local co = coroutine.create(function() return 9 end)
			local coOk, coVal = coroutine.resume(co)
			local cg = collectgarbage("count")
			local e1 = getfenv(1)
			setfenv(1, e1)
			local d = debug.traceback("ok", 1)
			local n = table.concat({ "a", "b" })
			local okProxy = if newproxy ~= nil then type(newproxy()) == "userdata" else true
			return k == 1 and v == 10 and pSum == 30 and rg == 10 and t[3] == 30
				and mt == "m" and not okErr and not okXp and xpRes == "handled"
				and coOk and coVal == 9 and type(cg) == "number"
				and type(d) == "string" and n == "ab" and okProxy
		]],
				{
					preset = "trusted",
					inheritHost = true,
					readOnly = true,
					libraries = { "base", "math", "string", "table", "coroutine", "debug" },
					instructionLimit = 50_000,
				}
			)
			sert.eq(okRoProxy, true, tostring(roProxyVal))
			sert.eq(roProxyVal, true)

			-- 3) Sandbox option branches & validation errors
			expectThrow(function()
				Ouro.sandbox("bad" :: any)
			end, "sandbox bad opts")
			expectThrow(function()
				Ouro.run("return 1", "bad" :: any)
			end, "run bad opts")
			expectThrow(function()
				Ouro.sandbox({ resourceLimits = "bad" :: any })
			end, "rl bad type")
			expectThrow(function()
				Ouro.sandbox({ resourceLimits = { maxTableSize = -1 } })
			end, "rl neg table")
			expectThrow(function()
				Ouro.sandbox({ resourceLimits = { maxPatternLength = -1 } })
			end, "rl neg patLen")
			expectThrow(function()
				Ouro.sandbox({ resourceLimits = { maxPatternSteps = -1 } })
			end, "rl neg patSteps")
			local sbOpt = Ouro.sandbox({
				preset = "strict",
				instructionLimit = false,
				callLimit = false,
				timeout = false,
				compile = { optimizationLevel = 0 },
				allowDirectives = true,
			})
			local fnOpt, errOpt = sbOpt:load("return 1 + 2", {
				allowDirectives = false,
				compile = { optimizationLevel = 1 },
				instructionLimit = false,
				callLimit = false,
				timeout = false,
				interruptInterval = 32,
			})
			sert.eq(errOpt, nil)
			expect(fnOpt ~= nil)
			sert.eq((fnOpt :: any)(), 3)
			local okSbSyntax, sbSyntaxErr = sbOpt:run("local = !!!")
			sert.eq(okSbSyntax, false)
			expect(type(sbSyntaxErr) == "string")
			local okRunSyntax, runSyntaxErr = Ouro.run("local = !!!", {
				preset = "strict",
				allowDirectives = false,
				compile = { optimizationLevel = 0 },
				instructionLimit = false,
			})
			sert.eq(okRunSyntax, false)
			expect(type(runSyntaxErr) == "string")
			local defSb = Ouro.sandbox()
			local defFork = defSb:fork()
			local okDefFork, defForkVal = defFork:run("return 6 * 7")
			sert.eq(okDefFork, true, tostring(defForkVal))
			sert.eq(defForkVal, 42)
			local customFork = defSb:fork({
				inheritHost = false,
				allowDirectives = true,
				compile = { optimizationLevel = 0 },
			})
			local okCustomFork, customForkVal = customFork:run("return 9")
			sert.eq(okCustomFork, true)
			sert.eq(customForkVal, 9)

			-- 4) Verifier negative coverage for rare opcodes & large proto (>2048 insns to grow scratchBuf)
			local bigLines = table.create(1200)
			bigLines[1] = "local s = 0"
			for i = 2, 1199 do
				bigLines[i] = "s += " .. tostring(i)
			end
			bigLines[1200] = "return s"
			local bigBc, bigCompErr = Ouro.compile(table.concat(bigLines, "\n"), { optimizationLevel = 0 })
			sert.eq(bigCompErr, nil)
			local okBigVer, bigVerErr = Ouro.Bytecode.verify(bigBc :: string)
			sert.eq(okBigVer, true, tostring(bigVerErr))

			local retInsn = encodeABC(Opcodes.LOP_RETURN, 0, 1, 0)
			local function mkMod(code: { any }, kTypes: { number }?, kValues: { any }?, extra: { [string]: any }?): any
				local proto: { [string]: any } = {
					id = 0,
					maxstacksize = 4,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = code,
					kTypes = kTypes or {},
					kValues = kValues or {},
					p = {},
				}
				if extra then
					for ek, ev in extra do
						proto[ek] = ev
					end
				end
				return {
					version = Tags.LBC_VERSION_TARGET,
					typesversion = Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = { proto },
				}
			end

			-- k[0] = IMPORT (pointing to k[1]="a"), k[1] = STRING "a", k[2] = NUMBER 1
			local validImp = bit32.bor(bit32.lshift(1, 30), bit32.lshift(1, 20))
			local impKT = { Tags.LBC_CONSTANT_IMPORT, Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_NUMBER }
			local impKV: { any } = { validImp, "a", 1 }
			local imp3BadId = bit32.bor(bit32.lshift(3, 30), bit32.lshift(1, 20), bit32.lshift(1, 10), 99)
			local imp3NonStr = bit32.bor(bit32.lshift(3, 30), bit32.lshift(1, 20), bit32.lshift(1, 10), 2)
			local imp2BadId = bit32.bor(bit32.lshift(2, 30), bit32.lshift(1, 20), bit32.lshift(99, 10))
			local imp2NonStr = bit32.bor(bit32.lshift(2, 30), bit32.lshift(1, 20), bit32.lshift(2, 10))
			local imp1BadId = bit32.bor(bit32.lshift(1, 30), bit32.lshift(99, 20))
			local imp1NonStr = bit32.bor(bit32.lshift(1, 30), bit32.lshift(2, 20))

			local badMods: { { mod: any, match: string } } = {
				{ mod = mkMod({ encodeABC(250, 0, 0, 0), retInsn }), match = "unsupported opcode" },
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_ADDK, 9, 0, 0), retInsn }, { Tags.LBC_CONSTANT_NUMBER }, { 1 }),
					match = "register out of bounds",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_ADDK, 0, 0, 9), retInsn }, { Tags.LBC_CONSTANT_NUMBER }, { 1 }),
					match = "constant index out of bounds",
				},
				{ mod = mkMod({ encodeABC(Opcodes.LOP_CALL, 9, 0, 0), retInsn }), match = "register out of bounds" },
				{
					mod = mkMod(
						{ encodeAD(Opcodes.LOP_GETGLOBAL, 9, 0), 0, retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "a" }
					),
					match = "register out of bounds",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_DUPTABLE, 9, 0), retInsn }, { Tags.LBC_CONSTANT_TABLE }, { {} }),
					match = "register out of bounds",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_DUPTABLE, 0, 9), retInsn }, { Tags.LBC_CONSTANT_TABLE }, { {} }),
					match = "constant index out of bounds",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_LOADK, 9, 0), retInsn }, { Tags.LBC_CONSTANT_NUMBER }, { 1 }),
					match = "register out of bounds",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_LOADK, 0, 9), retInsn }, { Tags.LBC_CONSTANT_NUMBER }, { 1 }),
					match = "constant index out of bounds",
				},
				{ mod = mkMod({ encodeABC(Opcodes.LOP_MOVE, 9, 0, 0), retInsn }), match = "register out of bounds" },
				{ mod = mkMod({ encodeABC(Opcodes.LOP_MOVE, 0, 9, 0), retInsn }), match = "register out of bounds" },
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_GETIMPORT, 0, 0), imp1BadId, retInsn }, impKT, impKV),
					match = "import aux constant index",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_GETIMPORT, 0, 0), imp1NonStr, retInsn }, impKT, impKV),
					match = "import aux piece must be string",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_GETIMPORT, 0, 0), imp2BadId, retInsn }, impKT, impKV),
					match = "import aux constant index",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_GETIMPORT, 0, 0), imp2NonStr, retInsn }, impKT, impKV),
					match = "import aux piece must be string",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_GETIMPORT, 0, 0), imp3BadId, retInsn }, impKT, impKV),
					match = "import aux constant index",
				},
				{
					mod = mkMod({ encodeAD(Opcodes.LOP_GETIMPORT, 0, 0), imp3NonStr, retInsn }, impKT, impKV),
					match = "import aux piece must be string",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_GETTABLE, 9, 0, 0), retInsn }),
					match = "register out of bounds",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_FASTCALL, 1, 0, 50), retInsn }),
					match = "fastcall target out of bounds",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_FASTCALL1, 1, 9, 0), retInsn }),
					match = "fastcall register out of bounds",
				},
				{
					mod = mkMod(
						{ encodeABC(Opcodes.LOP_FASTCALL2K, 1, 0, 1), 0, retInsn },
						{ Tags.LBC_CONSTANT_TABLE },
						{ {} }
					),
					match = "invalid fastcall constant type",
				},
				{
					mod = mkMod({
						encodeABC(Opcodes.LOP_FASTCALL, 1, 0, 2),
						encodeAD(Opcodes.LOP_GETIMPORT, 0, 0),
						imp1NonStr,
						retInsn,
					}, { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_NUMBER }, { "a", 1 }),
					match = "import aux piece must be string",
				},
				{
					mod = mkMod(
						{ encodeABC(Opcodes.LOP_FASTCALL, 1, 0, 1), encodeAD(Opcodes.LOP_GETGLOBAL, 0, 0), 0, retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "a" }
					),
					match = "fastcall target is not an instruction boundary",
				},
				{
					mod = mkMod(
						{ encodeABC(Opcodes.LOP_LOADKX, 9, 0, 0), 0, retInsn },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 }
					),
					match = "register out of bounds",
				},
				{
					mod = mkMod(
						{ encodeABC(Opcodes.LOP_LOADKX, 0, 0, 0), 9, retInsn },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 }
					),
					match = "constant index out of bounds",
				},
				{ mod = mkMod({ encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 5), retInsn }), match = "invalid child closure" },
				{ mod = mkMod({ encodeABC(Opcodes.LOP_ADD, 9, 0, 0), retInsn }), match = "register out of bounds" },
				{ mod = mkMod({ encodeABC(Opcodes.LOP_ADD, 0, 9, 0), retInsn }), match = "register out of bounds" },
				{ mod = mkMod({ encodeABC(Opcodes.LOP_ADD, 0, 0, 9), retInsn }), match = "register out of bounds" },
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_ANDK, 9, 0, 0), retInsn }, { Tags.LBC_CONSTANT_NUMBER }, { 1 }),
					match = "register out of bounds",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_ANDK, 0, 9, 0), retInsn }, { Tags.LBC_CONSTANT_NUMBER }, { 1 }),
					match = "register out of bounds",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_ANDK, 0, 0, 9), retInsn }, { Tags.LBC_CONSTANT_NUMBER }, { 1 }),
					match = "constant index out of bounds",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_ANDK, 0, 0, 0), retInsn }, { Tags.LBC_CONSTANT_TABLE }, { {} }),
					match = "invalid constant type for logical op",
				},
				{
					mod = mkMod(
						{ encodeABC(Opcodes.LOP_SUBRK, 9, 0, 0), retInsn },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 }
					),
					match = "register out of bounds",
				},
				{
					mod = mkMod(
						{ encodeABC(Opcodes.LOP_SUBRK, 0, 9, 0), retInsn },
						{ Tags.LBC_CONSTANT_NUMBER },
						{ 1 }
					),
					match = "constant index out of bounds",
				},
				{
					mod = mkMod(
						{ encodeABC(Opcodes.LOP_SUBRK, 0, 0, 0), retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "x" }
					),
					match = "arithmetic RK constant must be number",
				},
				{ mod = mkMod({ encodeAD(Opcodes.LOP_JUMP, 0, 50), retInsn }), match = "jump target out of bounds" },
				{
					mod = mkMod(
						{ encodeAD(Opcodes.LOP_JUMP, 0, 1), encodeAD(Opcodes.LOP_GETGLOBAL, 0, 0), 0, retInsn },
						{ Tags.LBC_CONSTANT_STRING },
						{ "a" }
					),
					match = "misaligned jump target",
				},
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_CLOSEUPVALS, 9, 0, 0), retInsn }),
					match = "register out of bounds",
				},
				{ mod = mkMod({ encodeABC(Opcodes.LOP_CONCAT, 0, 2, 1), retInsn }), match = "concat" },
				{
					mod = mkMod({ encodeABC(Opcodes.LOP_CAPTURE, 0, 0, 0), retInsn }),
					match = "unexpected standalone LOP_CAPTURE",
				},
				{ mod = mkMod({}), match = "empty proto code" },
			}
			for _, tc in badMods do
				local vOk, vErr = Ouro.Bytecode.verify(tc.mod)
				sert.eq(vOk, false, "verify should reject " .. tc.match)
				expect(type(vErr) == "string", "verify err for " .. tc.match)
				local lFn, lErr = Ouro.VM.loadProto(tc.mod)
				sert.eq(lFn, nil, "loadProto should reject " .. tc.match)
				expect(type(lErr) == "string", "loadProto err for " .. tc.match)
			end

			-- Bad mainid & malformed proto header via loadProto/verify
			local badMain = mkMod({ retInsn })
			badMain.mainid = 99
			local okBadMain, errBadMain = Ouro.Bytecode.verify(badMain)
			sert.eq(okBadMain, false)
			expect(string.find(tostring(errBadMain), "invalid main proto id", 1, true) ~= nil)

			local badMainNeg = mkMod({ retInsn })
			badMainNeg.mainid = -1
			local okBadMainNeg = Ouro.Bytecode.verify(badMainNeg)
			sert.eq(okBadMainNeg, false)
		end
	)

	test(
		"blocks host function extraction escapes across table.unpack, table.remove, callbacks, iterators, debug.info, and cloneFunction",
		function()
			local Ouro = require("../")
			local HostEnv = require("../src/VM/Internal/HostEnv")
			local hostGetfenv = assert(HostEnv.getfenv)
			local hostEnv = hostGetfenv(0)

			-- 1. Host callback returning raw getfenv -> for-in loop must not escape to host _G
			local okCb, resCb = Ouro.run(
				[[
				local fn = getFn()
				for e in fn, 0 do
					return e
				end
			]],
				{
					preset = "strict",
					globals = {
						getFn = function()
							return hostGetfenv
						end,
					},
				}
			)
			sert.eq(okCb, true)
			sert.eq(resCb == hostEnv, false)

			-- 2. Host callbacks returning 2, 3, and 4+ values (including multiret) wrap host functions
			local okRet, r1, r2, r3, r4 = Ouro.run(
				[[
				local a, b = ret2()
				local c, d, e = ret3()
				local f, g, h, i = ret4()
				local function sink(...) return select("#", ...), ... end
				local cnt, m1 = sink(ret4())
				for env in a, 0 do
					return env, b, d, i, cnt, m1
				end
			]],
				{
					preset = "strict",
					globals = {
						ret2 = function()
							return hostGetfenv, string.rep
						end,
						ret3 = function()
							return 1, hostGetfenv, string.gsub
						end,
						ret4 = function()
							return hostGetfenv, 2, 3, rawset
						end,
					},
				}
			)
			sert.eq(okRet, true)
			sert.eq(r1 == hostEnv, false)
			sert.eq(r2 == string.rep, false)
			sert.eq(r3 == hostGetfenv, false)
			sert.eq(r4 == rawset, false)

			-- 3. table.unpack (0, 1, 2, 3+ args) & table.remove wrap raw host functions from host tables
			local okUnp, u0, u1, u2a, u2b, u4a, u4d, remFn = Ouro.run(
				[[
				local n0 = select("#", table.unpack({}))
				local f1 = table.unpack(t1)
				local f2a, f2b = table.unpack(t2)
				local f4a, _, _, f4d = table.unpack(t4)
				local plain1, plain2, plain3 = table.unpack({ 1, 2, 3 })
				assert(plain1 == 1 and plain2 == 2 and plain3 == 3)
				local copy = table.clone(t1)
				local rf = table.remove(copy)
				return n0, f1, f2a, f2b, f4a, f4d, rf
			]],
				{
					preset = "strict",
					globals = {
						t1 = { hostGetfenv },
						t2 = { hostGetfenv, string.rep },
						t4 = { hostGetfenv, 1, "x", rawset },
					},
				}
			)
			sert.eq(okUnp, true)
			sert.eq(u0, 0)
			sert.eq(u1 == hostGetfenv, false)
			sert.eq(u2a == hostGetfenv, false)
			sert.eq(u2b == string.rep, false)
			sert.eq(u4a == hostGetfenv, false)
			sert.eq(u4d == rawset, false)
			sert.eq(remFn == hostGetfenv, false)

			-- 4. __iter returning raw getfenv and multi-variable custom iterators cannot escape
			local okIter, iterEnv, mv1, mv2, mv3, mv4 = Ouro.run(
				[[
				local raw = table.unpack(t0)
				local iterObj = setmetatable({}, { __iter = function() return raw, 0 end })
				local gotEnv
				for e in iterObj do
					gotEnv = e
					break
				end
				local done2, done3, done4 = false, false, false
				local a2, b2, a3, b3, c3, a4, b4, c4, d4
				for x, y in iterHost2, nil, nil do
					if done2 then break end
					done2 = true
					a2, b2 = x, y
				end
				for x, y, z in iterHost3, nil, nil do
					if done3 then break end
					done3 = true
					a3, b3, c3 = x, y, z
				end
				for w, x, y, z in iterHost4, nil, nil do
					if done4 then break end
					done4 = true
					a4, b4, c4, d4 = w, x, y, z
				end
				return gotEnv, a2, c3, d4, b4
			]],
				{
					preset = "strict",
					globals = {
						t0 = { hostGetfenv },
						iterHost2 = function()
							return hostGetfenv, string.rep
						end,
						iterHost3 = function()
							return 1, hostGetfenv, string.gsub
						end,
						iterHost4 = function()
							return 1, 2, hostGetfenv, rawset
						end,
					},
				}
			)
			sert.eq(okIter, true)
			sert.eq(iterEnv == hostEnv, false)
			sert.eq(mv1 == hostGetfenv, false)
			sert.eq(mv2 == string.gsub, false)
			sert.eq(mv3 == rawset, false)
			sert.eq(mv4, 2)

			-- 5. Nested host functions inside overrides mark env as needing host wrappers (even in unguarded Ouro.load)
			local nestedEnv = VM.createEnvironment({ globals = { t0 = { hostGetfenv, g = hostGetfenv } } })
			local fnNested = assert(Ouro.load(
				[[
				local a = t0[1]
				for e in a, 0 do
					return e
				end
			]],
				{ env = nestedEnv }
			))
			sert.eq(fnNested() == hostEnv, false)

			-- Large nested override table exceeding BFS budget (64) conservatively enables wrappers
			local bigNest: { [number]: number } = {}
			for i = 1, 70 do
				bigNest[i] = i
			end
			local bigEnv = VM.createEnvironment({ globals = { big = bigNest } })
			sert.eq(type(bigEnv), "table")

			-- 6. Read-only inheritHost proxy cannot be mutated via table.unpack(table.insert) + for-in
			local sbRo = Ouro.sandbox({
				inheritHost = true,
				readOnly = true,
				globals = { t0 = { table.insert } },
			})
			local okRoMut, mutVal = sbRo:run([[
				local ins = table.unpack(t0)
				local _okIter = pcall(function()
					for _ in ins, getfenv(1), 999 do
						break
					end
				end)
				return rawget(getfenv(1), 1)
			]])
			sert.eq(okRoMut, true)
			sert.eq(mutVal, nil)

			-- 7. string.gsub replacer wraps raw host functions and never leaks PatternMatch.luau filesystem path
			local okGsub, errGsub = Ouro.run(
				[[
				local rawRep = table.unpack(t0)
				local s = string.rep("a", 500)
				return string.gsub(s, "(.*)()", rawRep)
			]],
				{
					name = "=gsub_safe",
					preset = "strict",
					globals = { t0 = { string.rep } },
					resourceLimits = { maxStringLength = 1000, maxMemoryBytes = 50_000 },
				}
			)
			sert.eq(okGsub, false)
			expect(string.find(tostring(errGsub), "string length limit exceeded", 1, true) ~= nil, tostring(errGsub))
			sert.eq(string.find(tostring(errGsub), "PatternMatch", 1, true), nil)

			-- 8. table.sort wraps comparator functions
			local okSort, sortOut = Ouro.run(
				[[
				local arr = { 3, 1, 2 }
				table.sort(arr, function(a, b) return a < b end)
				return arr[1], arr[3]
			]],
				{ preset = "strict" }
			)
			sert.eq(okSort, true)
			sert.eq(sortOut, 1)

			-- 9. debug.info never leaks host thread level 0 coroutine.resume to sandboxed guests
			local fnProbe = assert(Ouro.load(
				[[
				return function(co)
					return debug.info(co, 0, "snf")
				end
			]],
				{ env = VM.createEnvironment({ libraries = { "base", "debug" } }) }
			))
			local probe = fnProbe()
			local hostMain = coroutine.running()
			local childCo = coroutine.create(function()
				return probe(hostMain)
			end)
			local okProbe, pS, pN, pF = coroutine.resume(childCo)
			sert.eq(okProbe, true)
			sert.eq(pS, nil)
			sert.eq(pN, nil)
			sert.eq(pF, nil)

			-- 10. VM.cloneFunction tightens resourceLimits element-wise with target env (never loosens)
			local sbLoose = Ouro.sandbox({ preset = "balanced", globals = { tag = "loose" } })
			local sbTight = Ouro.sandbox({
				preset = "strict",
				globals = { tag = "tight" },
				resourceLimits = { maxStringLength = 10 },
			})
			local innerLoose = assert(sbLoose:load("return function() return tag, string.rep('x', 50) end"))()
			local clonedTight = assert(VM.cloneFunction(innerLoose, { env = sbTight.env }))
			local okCloneTight, errCloneTight = pcall(clonedTight)
			sert.eq(okCloneTight, false)
			expect(
				string.find(tostring(errCloneTight), "string length limit exceeded", 1, true) ~= nil,
				tostring(errCloneTight)
			)

			-- Cloning from trusted (nil resourceLimits) into tight env also enforces target env limits
			local sbTrusted = Ouro.sandbox({ preset = "trusted" })
			local innerTrusted = assert(sbTrusted:load("return function() return string.rep('x', 50) end"))()
			local clonedFromTrusted = assert(VM.cloneFunction(innerTrusted, { env = sbTight.env }))
			sert.eq(pcall(clonedFromTrusted), false)

			-- Cloning from tight into balanced keeps tighter maxStringLength=10
			local innerTight = assert(sbTight:load("return function() return string.rep('x', 50) end"))()
			local clonedToBalanced = assert(VM.cloneFunction(innerTight, { env = sbLoose.env }))
			sert.eq(pcall(clonedToBalanced), false)
		end
	)

	test(
		"enforces maxMemoryBytes pre-allocation guards without maxStringLength/maxBufferSize and maxStringLength on upper/lower/reverse/sub/unpack",
		function()
			local Ouro = require("../")

			-- Pre-allocation memory checks must reject oversized single allocations immediately before host alloc
			local memOnly: Types.RunOptions = { preset = "trusted", resourceLimits = { maxMemoryBytes = 1024 } }
			local preAllocCases = {
				"return buffer.create(200000000)",
				"return string.rep('a', 200000000)",
				"return string.pack('c200000000', 'a')",
				"return string.format('%50000s', 'a')",
				"return string.format('%.50000f', 1.5)",
				"return table.concat({ string.rep('a', 600), string.rep('b', 600) })",
				"return utf8.char(table.unpack(table.create(1200, 65)))",
				"return os.date(string.rep('%c', 200))",
				"local b = buffer.create(512); return buffer.readstring(b, 0, 512) .. buffer.tostring(b)",
			}
			for _, src in preAllocCases do
				local ok, err = Ouro.run(src, memOnly)
				sert.eq(ok, false, "expected memory limit error for: " .. src)
				expect(
					string.find(tostring(err), "memory limit exceeded", 1, true) ~= nil,
					src .. " -> " .. tostring(err)
				)
			end

			-- maxStringLength alone (without maxMemoryBytes) must bound upper, lower, reverse, sub, and unpack
			local big = string.rep("AbCdEfGhIj", 30) -- 300 bytes
			local strOnlyOpts: Types.RunOptions = {
				preset = "trusted",
				globals = { big = big },
				resourceLimits = { maxStringLength = 100 },
			}
			for _, expr in
				{
					"return string.upper(big)",
					"return string.lower(big)",
					"return string.reverse(big)",
					"return string.sub(big, 1, 200)",
					"return string.unpack('c200', big)",
				}
			do
				local ok, err = Ouro.run(expr, strOnlyOpts)
				sert.eq(ok, false, "expected string length limit on: " .. expr)
				expect(
					string.find(tostring(err), "string length limit exceeded", 1, true) ~= nil,
					expr .. " -> " .. tostring(err)
				)
			end
			-- Short slices within maxStringLength succeed
			local okShort, shortVal = Ouro.run("return string.upper(string.sub(big, 1, 10))", strOnlyOpts)
			sert.eq(okShort, true)
			sert.eq(shortVal, "ABCDEFGHIJ")
		end
	)

	test(
		"covers Sandbox:fork overlays, hidden global propagation, compile directives, and PatternMatch edge cases",
		function()
			local Ouro = require("../")

			-- Invalid libraries argument must throw cleanly
			sert.throws(function()
				Ouro.sandbox({ libraries = "math" :: any })
			end, "libraries")

			-- Mutable inheritHost parent hiding globals via :set(name, nil), then forked read-only and mutable
			local hostHidden = Ouro.sandbox({
				preset = "trusted",
				readOnly = false,
				inheritHost = true,
				globals = { secret = "top" },
			})
			hostHidden:set("print", nil)
			local roFork = hostHidden:fork({ readOnly = true, inheritHost = true })
			local roFork2 = roFork:fork()
			local okHidden, hPrint, hSecret = roFork2:run("return print, secret")
			sert.eq(okHidden, true)
			sert.eq(hPrint, nil)
			sert.eq(hSecret, "top")

			-- Mutable parent with hidden globals forked with overrides, preset switch, and allowDirectives
			local mutParent = Ouro.sandbox({
				preset = "strict",
				readOnly = false,
				globals = { token = "abc" },
			})
			mutParent:set("tostring", nil)
			local mutChild = mutParent:fork({
				globals = { token = "xyz", extra = 7 },
				compile = { allowDirectives = false },
			})
			local okM1, mToken, mExtra, mTostring = mutChild:run("--!optimize 0\nreturn token, extra, tostring")
			sert.eq(okM1, true)
			sert.eq(mToken, "xyz")
			sert.eq(mExtra, 7)
			sert.eq(mTostring, nil)

			local strictForkFromBalanced = mutParent:fork({
				preset = "strict",
				readOnly = true,
				inheritHost = false,
			})
			local okS, sTostring = strictForkFromBalanced:run("return tostring")
			sert.eq(okS, true)
			sert.eq(sTostring, nil)

			-- Sandbox:load respects compile.allowDirectives override
			local loadedNoDir = strictForkFromBalanced:load("--!optimize 2\nreturn 11 + 22", {
				compile = { allowDirectives = false },
			})
			sert.eq(assert(loadedNoDir)(), 33)

			-- Guarded PatternMatch edge cases under resourceLimits
			local patOpts: Types.RunOptions = {
				preset = "trusted",
				resourceLimits = { maxPatternLength = 64, maxPatternSteps = 5000, maxStringLength = 512 },
			}
			local okPat, p1, p2, p3, p4, p5, p6, p7 = Ouro.run(
				[[
				local bEmpty = string.find("", "%b()")
				local bShort = string.find("(", "%b()")
				local bUnclosed = string.find("(abc", "%b()")
				local capMismatch = string.match("ab", "^(a)%1$")
				local minMismatch = string.match("abc", "a.-z")
				local escPunct = string.match("a?b", "a%?b")
				local litGmatch = {}
				for w in string.gmatch("hello world", "zzz") do
					litGmatch[#litGmatch + 1] = w
				end
				return bEmpty, bShort, bUnclosed, capMismatch, minMismatch, escPunct, #litGmatch
			]],
				patOpts
			)
			sert.eq(okPat, true)
			sert.eq(p1, nil)
			sert.eq(p2, nil)
			sert.eq(p3, nil)
			sert.eq(p4, nil)
			sert.eq(p5, nil)
			sert.eq(p6, "a?b")
			sert.eq(p7, 0)

			-- Bad string/number coercion errors in pattern matcher
			local okBadArg, errBadArg = Ouro.run("return string.find({}, 'a')", patOpts)
			sert.eq(okBadArg, false)
			expect(string.find(tostring(errBadArg), "string expected", 1, true) ~= nil, tostring(errBadArg))

			local okBadBal, errBadBal = Ouro.run("return string.find('()', '%b(')", patOpts)
			sert.eq(okBadBal, false)
			expect(string.find(tostring(errBadBal), "missing arguments", 1, true) ~= nil, tostring(errBadBal))

			local okBadCap, errBadCap = Ouro.run("return string.find('xy', '.)')", patOpts)
			sert.eq(okBadCap, false)
			expect(string.find(tostring(errBadCap), "invalid pattern capture", 1, true) ~= nil, tostring(errBadCap))
		end
	)

	test("flushes DispatchGuarded insnCount on throwing fast paths inside pcall loops", function()
		local Ouro = require("../")
		local cases = {
			{
				label = "namecall missing method",
				body = [[
					for i = 1, 500 do
						local _okP = pcall(function()
							local s = 0
							for j = 1, 17 do
								s += j
							end
							return ({}):missingMethod(s)
						end)
					end
					return true
				]],
			},
			{
				label = "frozen table field write",
				body = [[
					for i = 1, 500 do
						local _okP = pcall(function()
							local s = 0
							for j = 1, 17 do
								s += j
							end
							local t = table.freeze({})
							t.k = s
						end)
					end
					return true
				]],
			},
			{
				label = "numeric for invalid start",
				body = [[
					for i = 1, 500 do
						local _okP = pcall(function()
							local s = 0
							for j = 1, 17 do
								s += j
							end
							for k = "bad", 10 do
								s += k
							end
						end)
					end
					return true
				]],
			},
		}
		for _, tc in cases do
			local sb = Ouro.sandbox({ preset = "strict", instructionLimit = 5000 })
			local ok, err = sb:run(tc.body)
			sert.eq(ok, false, "expected instruction limit on: " .. tc.label)
			expect(string.find(tostring(err), "instruction limit", 1, true) ~= nil, tc.label .. " -> " .. tostring(err))
		end
	end)

	test("blocks FASTCALL and GETIMPORT after Sandbox:set(name, nil) including across fork", function()
		local Ouro = require("../")
		local sb = Ouro.sandbox({ preset = "balanced" })
		sb:set("bit32", nil)
		sb:set("pcall", nil)

		sert.eq(sb:get("bit32"), nil)
		sert.eq(sb:get("pcall"), nil)
		sert.eq((sb:run("return bit32.band(3, 1)")), false)
		sert.eq((sb:run("return pcall(function() return 1 end)")), false)

		local forked = sb:fork()
		sert.eq(forked:get("bit32"), nil)
		sert.eq(forked:get("pcall"), nil)
		sert.eq((forked:run("return bit32.band(3, 1)")), false)
		sert.eq((forked:run("return pcall(function() return 1 end)")), false)
	end)

	test("enforces tostring maxStringLength and instructionLimit across all call shapes", function()
		local Ouro = require("../")
		local strOpts: Types.RunOptions = {
			preset = "strict",
			resourceLimits = { maxStringLength = 5 },
		}
		local strCases = {
			"local s = tostring(123456); return s",
			"return tostring(123456)",
			"local a, b = tostring(123456); return a",
			"local f = tostring; return f(123456)",
			"return tostring(setmetatable({}, { __tostring = function() return '123456' end }))",
		}
		for _, src in strCases do
			local ok, err = Ouro.run(src, strOpts)
			sert.eq(ok, false, "expected string length limit on: " .. src)
			expect(string.find(tostring(err), "string length limit", 1, true) ~= nil, src .. " -> " .. tostring(err))
		end

		local insnOpts: Types.RunOptions = {
			preset = "strict",
			instructionLimit = 500,
		}
		local okLoop, errLoop = Ouro.run(
			[[
				local t = setmetatable({}, {
					__tostring = function()
						while true do
						end
					end,
				})
				local s = tostring(t)
				return s
			]],
			insnOpts
		)
		sert.eq(okLoop, false)
		expect(string.find(tostring(errLoop), "instruction limit", 1, true) ~= nil, tostring(errLoop))
	end)

	test("isolates cross-sandbox vmError chunk names and memory budgets", function()
		local Ouro = require("../")
		local innerSb = Ouro.sandbox({ preset = "balanced" })
		local innerFactory = assert(innerSb:load(
			[[
				return function()
					local ok1, err1 = pcall(function()
						error("probe", 4)
					end)
					local ok2, err2
					for _ = 1, 20 do
						ok2, err2 = pcall(function()
							error(string.rep("x", 60), 4)
						end)
					end
					return ok1, err1, ok2, err2
				end
			]],
			{ name = "=inner_untrusted" }
		))
		local innerProbe = innerFactory()

		local outerSb = Ouro.sandbox({
			preset = "balanced",
			globals = { innerProbe = innerProbe },
			resourceLimits = { maxMemoryBytes = 512 },
		})
		local outerFn = assert(outerSb:load(
			[[
				local function outerFrame()
					return innerProbe()
				end
				local ok1, err1, ok2, err2 = outerFrame()
				local probe = table.create(1, "alive")
				return ok1, err1, ok2, err2, probe[1]
			]],
			{ name = "=outer_secret_chunk" }
		))
		local okOuter, ok1, err1, ok2, err2, alive = pcall(outerFn)
		sert.eq(okOuter, true, tostring(ok1))
		sert.eq(ok1, false)
		sert.eq(ok2, false)
		sert.eq(alive, "alive")
		sert.eq(string.find(tostring(err1), "outer_secret_chunk", 1, true), nil)
		sert.eq(string.find(tostring(err2), "outer_secret_chunk", 1, true), nil)
		expect(string.find(tostring(err1), "probe", 1, true) ~= nil, tostring(err1))
	end)

	test("rejects forward-referenced vector key metatables in Bytecode.verify without tripping __index", function()
		local Ouro = require("../")
		local Opcodes = BytecodeDefs.Opcodes
		local retInsn = Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0)

		local function makeVecProtoMod(tableTag: number, tableVal: any, vecVal: any): Types.ProtoModule
			local proto: any = {
				id = 0,
				maxstacksize = 4,
				numparams = 0,
				nups = 0,
				isvararg = false,
				flags = 0,
				code = { retInsn },
				kTypes = { tableTag, Tags.LBC_CONSTANT_VECTOR },
				kValues = { tableVal, vecVal },
				p = {},
				linedefined = 1,
			}
			return {
				version = Tags.LBC_VERSION_TARGET,
				typesversion = Tags.LBC_TYPE_VERSION_TARGET,
				strings = {},
				mainid = 0,
				protos = { proto },
			}
		end

		local tripped1 = false
		local vecProxy1 = setmetatable({}, {
			__index = function()
				tripped1 = true
				return 0
			end,
		})
		local pm1 = makeVecProtoMod(Tags.LBC_CONSTANT_TABLE, { keys = { 1 }, length = 1 }, vecProxy1)
		local ok1, err1 = Ouro.Bytecode.verify(pm1)
		sert.eq(ok1, false)
		expect(type(err1) == "string", tostring(err1))
		sert.eq(tripped1, false)

		local tripped2 = false
		local vecProxy2 = setmetatable({}, {
			__index = function()
				tripped2 = true
				return 0
			end,
		})
		local pm2 = makeVecProtoMod(
			Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS,
			{ keys = { 1 }, constants = { -1 }, length = 1 },
			vecProxy2
		)
		local ok2, err2 = Ouro.Bytecode.verify(pm2)
		sert.eq(ok2, false)
		expect(type(err2) == "string", tostring(err2))
		sert.eq(tripped2, false)
	end)

	test("does not leak hostReentryDepth or xpcallCaptureDepth when pushEntryFrame hits memory limit", function()
		local Ouro = require("../")
		local varargBc = assert(Ouro.compile("return ..."))
		local cleanFn = assert(Ouro.load("return function(x) return x + 1 end"))()

		local function makeTightVararg(): (...any) -> ...any
			return assert(Ouro.load(varargBc, {
				mode = "binary",
				resourceLimits = { maxMemoryBytes = 32 },
			}))
		end

		-- 70 consecutive top-level host calls failing in pushEntryFrame vararg allocation
		for _ = 1, 70 do
			local ok, err = pcall(makeTightVararg(), 1, 2, 3, 4)
			sert.eq(ok, false)
			expect(string.find(tostring(err), "memory limit", 1, true) ~= nil, tostring(err))
		end
		sert.eq(cleanFn(41), 42)

		-- 70 consecutive host-reentry calls (entryDepth > 0) and xpcall calls failing in pushEntryFrame
		local reentryDriver = assert(Ouro.load([[
				return function(runHostBurst, makeTight)
					runHostBurst()
					for _ = 1, 70 do
						local ok, err = pcall(function()
							return xpcall(makeTight(), function(e)
								return e
							end, 1, 2, 3, 4)
						end)
						assert(not ok, "expected pushEntryFrame memory limit failure")
						assert(string.find(tostring(err), "memory limit", 1, true) ~= nil, tostring(err))
					end
					return true
				end
			]]))()

		local okReentry, resReentry = pcall(reentryDriver, function()
			for _ = 1, 70 do
				local ok, err = pcall(makeTightVararg(), 1, 2, 3, 4)
				sert.eq(ok, false)
				expect(string.find(tostring(err), "memory limit", 1, true) ~= nil, tostring(err))
			end
			sert.eq(cleanFn(99), 100)
		end, makeTightVararg)
		sert.eq(okReentry, true, tostring(resReentry))
		sert.eq(resReentry, true)
		sert.eq(cleanFn(6), 7)
	end)

	test("handles PatternMatch CAP_POSITION backreference and NaN init without hanging", function()
		local PatternMatch = require("../src/VM/Internal/PatternMatch")

		sert.eq(PatternMatch.find("aaa", "()a%1"), nil)

		local gmatchCount = 0
		for _ in PatternMatch.gmatch("aaa", "()a%1") do
			gmatchCount += 1
		end
		sert.eq(gmatchCount, 0)

		local s, e = PatternMatch.find("abc", "a", 0 / 0)
		sert.eq(s, 1)
		sert.eq(e, 1)
	end)

	test("preserves Sandbox:set('math', nil) removal across mutable and readOnly forks", function()
		local Ouro = require("../")
		local sb = Ouro.sandbox({ preset = "balanced" })
		sb:set("math", nil)

		sert.eq(sb:get("math"), nil)
		local forked = sb:fork()
		sert.eq(forked:get("math"), nil)
		sert.eq((forked:run("return math.abs(-42)")), false)

		local roFork = sb:fork({ readOnly = true })
		sert.eq(roFork:get("math"), nil)
		sert.eq((roFork:run("return math.abs(-42)")), false)

		-- inheritHost -> readOnly fork -> writable fork -> set/unset -> base-changing fork must not resurrect hidden globals
		local ih = Ouro.sandbox({ inheritHost = true })
		ih:set("string", nil)
		local ro = ih:fork({ readOnly = true })
		local rw = ro:fork({ readOnly = false })
		rw:set("string", {})
		rw:set("string", nil)
		local gc = rw:fork({ libraries = { "base", "string" } })
		sert.eq(gc:get("string"), nil)
		sert.eq((gc:run("return string == nil")), true)
	end)

	test("rejects forward-referenced vector table keys without invoking untrusted __eq", function()
		local Ouro = require("../")
		local Tags = Ouro.Bytecode.Tags
		local invoked = false
		local evilKey = setmetatable({}, {
			__eq = function()
				invoked = true
				error("host __eq executed")
			end,
		})
		local crafted = {
			version = 14,
			typesversion = 3,
			strings = {},
			protos = {
				{
					id = 0,
					maxstacksize = 2,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { bit32.bor(Ouro.Bytecode.Opcodes.LOP_RETURN, bit32.lshift(1, 16)) },
					kTypes = { Tags.LBC_CONSTANT_TABLE, Tags.LBC_CONSTANT_VECTOR },
					kValues = {
						{ length = 1, keys = { 1 } },
						{ evilKey, 0, 0 },
					},
					p = {},
				},
			},
			mainid = 0,
		}
		local ok, err = Ouro.Bytecode.verify(crafted :: any)
		sert.eq(ok, false)
		sert.eq(invoked, false)
		expect(string.find(tostring(err), "invalid vector constant", 1, true) ~= nil, tostring(err))
	end)

	test("PatternMatch accepts string-coercible NaN init arguments matching Luau 0.749", function()
		local Ouro = require("../")
		for _, preset in { "strict", "balanced", "trusted" } do
			local okFind, s, e = Ouro.run('return string.find("abc", "a", "nan")', { preset = preset :: any })
			sert.eq(okFind, true)
			sert.eq(s, 1)
			sert.eq(e, 1)

			local okMatch, m = Ouro.run('return string.match("abc", "a", "NaN")', { preset = preset :: any })
			sert.eq(okMatch, true)
			sert.eq(m, "a")

			local okGsub, out, n = Ouro.run('return string.gsub("aaa", "a", "b", "-nan")', { preset = preset :: any })
			sert.eq(okGsub, true)
			sert.eq(out, "aaa")
			sert.eq(n, 0)
		end
	end)

	test("blocks table.foreach/foreachi/sort element leaks and non-yieldable sort bypasses", function()
		local Ouro = require("../")
		local hostBag = { gf = getfenv, di = debug.info, sr = string.rep }

		-- table.foreach & table.foreachi wrap yielded values
		local okFe, feRes = Ouro.run(
			[[
local leaked
table.foreach(bag, function(k, v)
	if k == "gf" then
		leaked = v
	end
end)
local ok, res = pcall(leaked, 0)
return ok, type(res)
]],
			{ preset = "strict", globals = { bag = hostBag } }
		)
		sert.eq(okFe, true)
		-- Under strict, getfenv is wrapped by vmGetfenv and cannot escape to host env
		sert.eq(feRes, true)

		local okRawLeak, rawLeaked = Ouro.run(
			[[
local seen = {}
table.foreach(bag, function(k, v) seen[k] = v end)
local hostArr = { bag.gf, bag.di }
local seenI = {}
table.foreachi(hostArr, function(i, v) seenI[i] = v end)
local cloned = table.clone(hostArr)
local sortSeen = {}
table.sort(cloned, function(a, b)
	sortSeen[1] = a
	sortSeen[2] = b
	return false
end)
return seen.gf == rawGf, seenI[1] == rawGf, sortSeen[1] == rawGf, sortSeen[2] == rawGf
]],
			{ preset = "strict", globals = { bag = hostBag, rawGf = getfenv } }
		)
		-- Because rawGf and bag.gf are both wrapped to vmGetfenv, check that none is host getfenv!
		sert.eq(okRawLeak, true)
		sert.eq(rawLeaked, true)

		-- Verify directly on host side that returned values from foreach/foreachi/sort are NOT raw host functions
		local okCheck, a, b, c = Ouro.run(
			[[
local outA, outB, outC
table.foreach(bag, function(k, v) if k == "gf" then outA = v end end)
table.foreachi(arr, function(i, v) if i == 1 then outB = v end end)
local arr2 = table.clone(arr)
table.sort(arr2, function(x, y) outC = x return false end)
return outA, outB, outC
]],
			{ preset = "strict", globals = { bag = hostBag, arr = { getfenv, debug.info } } }
		)
		sert.eq(okCheck, true)
		expect(a ~= getfenv, "table.foreach must not leak raw host getfenv")
		expect(b ~= getfenv, "table.foreachi must not leak raw host getfenv")
		expect(c ~= getfenv and c ~= debug.info, "table.sort comparator must not leak raw host functions")

		-- table.sort comparator cannot yield across C-call boundary
		local okYield, yieldRes = Ouro.run(
			[[
local co = coroutine.create(function()
	local t = { 2, 1 }
	table.sort(t, function(a, b)
		coroutine.yield("escaped")
		return a < b
	end)
end)
local ok, err = coroutine.resume(co)
return ok, tostring(err)
]],
			{ preset = "balanced", libraries = { "base", "table", "coroutine" } }
		)
		sert.eq(okYield, true)
		sert.eq(yieldRes, false)
	end)

	test("wraps LBF_GETMETATABLE and vmGetmetatable results in unguarded and guarded VMs", function()
		local Ouro = require("../")
		local tFn = setmetatable({}, { __metatable = getfenv })
		local tStr = setmetatable({}, { __metatable = string })
		for _, cfg in
			{
				{ rl = nil :: any, lim = nil :: number? },
				{ rl = { maxStringLength = 64 } :: any, lim = 50000 :: number? },
			}
		do
			local ok, fnVal, strVal, okFast, fastVal = Ouro.run(
				[[
local g = getmetatable
local m1 = g(tFn)
local m2 = g(tStr)
local m3 = getmetatable(tFn)
return m1, m2, m3 == m1, m3
]],
				{
					globals = { tFn = tFn, tStr = tStr },
					instructionLimit = cfg.lim,
					resourceLimits = cfg.rl,
					compile = { optimizationLevel = 2 },
				}
			)
			sert.eq(ok, true)
			expect(fnVal ~= getfenv, "dynamic getmetatable must wrap host getfenv")
			expect(fastVal ~= getfenv, "LBF_GETMETATABLE fastcall must wrap host getfenv")
			sert.eq(okFast, true)
			expect(strVal ~= string, "getmetatable must wrap host string library")
		end
	end)

	test("refreshes needsHostWrappers after setfenv(1, ...) and setfenv(2, ...) in runLoopFast", function()
		local Ouro = require("../")
		local altEnv = { leak = getfenv, s = string }
		local ok1, f1 = Ouro.run(
			[[
local x = 1
setfenv(1, altEnv)
return leak
]],
			{ globals = { altEnv = altEnv } }
		)
		sert.eq(ok1, true)
		expect(f1 ~= getfenv, "setfenv(1, ...) must refresh needsHostWrappers")

		local ok2, f2 = Ouro.run(
			[[
local function swap()
	setfenv(2, altEnv)
end
swap()
return leak
]],
			{ globals = { altEnv = altEnv } }
		)
		sert.eq(ok2, true)
		expect(f2 ~= getfenv, "setfenv(2, ...) must refresh caller needsHostWrappers")
	end)

	test(
		"enforces sticky maxMemoryBytes abort across xpcall, host pcall, varargs, and string.rep/table.concat",
		function()
			local Ouro = require("../")
			-- xpcall cannot swallow maxMemoryBytes abort
			local okXp, errXp = Ouro.run(
				[[
local ranHandler = false
local ok, err = xpcall(function()
	local t = {}
	for i = 1, 10000 do
		t[i] = string.rep("x", 64)
	end
end, function()
	ranHandler = true
	return "swallowed"
end)
return ok, err, ranHandler
]],
				{ resourceLimits = { maxMemoryBytes = 8192, maxStringLength = 65536 } }
			)
			sert.eq(okXp, false)
			expect(string.find(tostring(errXp), "memory", 1, true) ~= nil, tostring(errXp))

			-- Host pcall callback cannot swallow maxMemoryBytes abort
			local hostPcallCalled = false
			local okHost, errHost = Ouro.run(
				[[
local ok, err = hostWrap(function()
	local t = {}
	for i = 1, 10000 do
		t[i] = string.rep("a", 64)
	end
end)
return ok, err
]],
				{
					globals = {
						hostWrap = function(cb: () -> ())
							hostPcallCalled = true
							return pcall(cb)
						end,
					},
					resourceLimits = { maxMemoryBytes = 8192, maxStringLength = 65536 },
				}
			)
			sert.eq(hostPcallCalled, true)
			sert.eq(okHost, false)
			expect(string.find(tostring(errHost), "memory", 1, true) ~= nil, tostring(errHost))

			-- string.rep and table.concat with maxMemoryBytes < maxStringLength abort uncatchably
			local okRep, errRep = Ouro.run(
				[[
local ok, err = pcall(string.rep, "a", 4096)
return ok, err
]],
				{ resourceLimits = { maxMemoryBytes = 1024, maxStringLength = 65536 } }
			)
			sert.eq(okRep, false)
			expect(string.find(tostring(errRep), "memory", 1, true) ~= nil, tostring(errRep))

			local okCat, errCat = Ouro.run(
				[[
local t = {}
for i = 1, 64 do t[i] = "aaaaaaaaaaaaaaaa" end
local ok, err = pcall(table.concat, t)
return ok, err
]],
				{ resourceLimits = { maxMemoryBytes = 1024, maxStringLength = 65536 } }
			)
			sert.eq(okCat, false)
			expect(string.find(tostring(errCat), "memory", 1, true) ~= nil, tostring(errCat))

			-- pushInVmPcallFrame charges varargs memory
			local okVar, errVar = Ouro.run(
				[[
local function noop(...) return ... end
local args = table.create(128, 1)
for i = 1, 50 do
	local _okNoop = pcall(noop, table.unpack(args))
end
]],
				{ resourceLimits = { maxMemoryBytes = 4096 } }
			)
			sert.eq(okVar, false)
			expect(string.find(tostring(errVar), "memory", 1, true) ~= nil, tostring(errVar))
		end
	)

	test("enforces PatternMatch capture budgets, backreference/bracket steps, and non-yieldable gsub", function()
		local Ouro = require("../")
		-- Capture maxStringLength enforcement on find/match/gmatch/gsub
		local big = string.rep("a", 500)
		local rlCap: any = { maxStringLength = 100 }
		for _, expr in
			{
				'return string.find(big, "(a+)")',
				'return string.match(big, "(a+)")',
				'for c in string.gmatch(big, "(a+)") do return c end',
				'return string.gsub(big, "(a+)", function(c) return "x" end)',
			}
		do
			local ok, err =
				Ouro.run(expr, { globals = { big = big }, instructionLimit = 100000, resourceLimits = rlCap })
			sert.eq(ok, false)
			expect(string.find(tostring(err), "string length", 1, true) ~= nil, expr .. " -> " .. tostring(err))
		end

		-- Backreference (%1) and bracket-class ([...]) step budgets
		local okBack, errBack = Ouro.run('return string.find(s, "(a+)%1")', {
			globals = { s = string.rep("a", 4000) },
			resourceLimits = { maxPatternSteps = 1500, maxStringLength = 8192 },
		})
		sert.eq(okBack, false)
		expect(string.find(tostring(errBack), "pattern", 1, true) ~= nil, tostring(errBack))

		local bigClass = "[" .. string.rep("a", 400) .. "]"
		local okBr, errBr = Ouro.run("return string.find(s, pat)", {
			globals = { s = string.rep("z", 200), pat = bigClass },
			resourceLimits = { maxPatternSteps = 5000, maxStringLength = 8192 },
		})
		sert.eq(okBr, false)
		expect(string.find(tostring(errBr), "pattern", 1, true) ~= nil, tostring(errBr))

		-- Non-yieldable string.gsub under resourceLimits
		local okGsubYield, gsubRes = Ouro.run(
			[[
local co = coroutine.create(function()
	return string.gsub("abc", "a", function()
		coroutine.yield("nope")
		return "z"
	end)
end)
local ok, err = coroutine.resume(co)
return ok, tostring(err)
]],
			{ preset = "balanced", libraries = { "base", "string", "coroutine" } }
		)
		sert.eq(okGsubYield, true)
		sert.eq(gsubRes, false)
	end)

	test("enforces maxTableSize on negative-index/hash table.insert and rawset", function()
		local Ouro = require("../")
		local okNeg, errNeg = Ouro.run(
			[[
local t = {}
for i = 1, 30 do
	table.insert(t, -i, i)
end
]],
			{ resourceLimits = { maxTableSize = 10 } }
		)
		sert.eq(okNeg, false)
		expect(string.find(tostring(errNeg), "table size", 1, true) ~= nil, tostring(errNeg))

		local okHash, errHash = Ouro.run(
			[[
local t = { a = 1, b = 2, c = 3, d = 4, e = 5, f = 6 }
for i = 1, 10 do
	table.insert(t, i)
end
]],
			{ resourceLimits = { maxTableSize = 8 } }
		)
		sert.eq(okHash, false)
		expect(string.find(tostring(errHash), "table size", 1, true) ~= nil, tostring(errHash))

		local okRaw, errRaw = Ouro.run(
			[[
local t = {}
for i = 1, 20 do
	rawset(t, "k" .. i, i)
end
]],
			{ resourceLimits = { maxTableSize = 8 } }
		)
		sert.eq(okRaw, false)
		expect(string.find(tostring(errRaw), "table size", 1, true) ~= nil, tostring(errRaw))
	end)

	test("wraps Sandbox:set nested tables, metatable proxies, string.gsub, and freezes roProxy", function()
		local Ouro = require("../")
		local box = Ouro.sandbox({ preset = "trusted" })
		local ok1 = box:run("return 1")
		sert.eq(ok1, true)

		-- Adding nested host functions via Sandbox:set invalidates clean-env cache
		box:set("api", { gf = getfenv, di = debug.info })
		box:set("proxy", setmetatable({}, { __index = { gf = getfenv } }))
		local ok2, gf1, di1, gf2 = box:run("return api.gf, api.di, proxy.gf")
		sert.eq(ok2, true)
		expect(gf1 ~= getfenv, "Sandbox:set nested host getfenv must be wrapped")
		expect(di1 ~= debug.info, "Sandbox:set nested host debug.info must be wrapped")
		expect(gf2 ~= getfenv, "Sandbox:set metatable proxy host getfenv must be wrapped")

		-- string.gsub under trusted wraps VM callback cleanly (no raw host pcall error)
		local ok3, gsubOut = box:run('return string.gsub("ab", "(.)", function(c) return string.upper(c) end)')
		sert.eq(ok3, true)
		sert.eq(gsubOut, "AB")

		-- roProxy is frozen and resists rawset/table.clear
		local roEnv = VM.createEnvironment({ globals = { x = 1 }, readOnly = true, inheritHost = true })
		sert.eq(table.isfrozen(roEnv), true)
		local okRoRaw = pcall(rawset, roEnv, "hack", 1)
		sert.eq(okRoRaw, false)
		local okRoClear = pcall(table.clear, roEnv)
		sert.eq(okRoClear, false)
	end)

	test("wraps direct pushEntryFrame arguments and host-callback table returns", function()
		local Ouro = require("../")
		local fn = assert(Ouro.load("return function(a, b) return a, b.gf end"))()
		local outA, outB = fn(getfenv, { gf = getfenv })
		expect(outA ~= getfenv, "direct entry argument host function must be wrapped")
		expect(outB ~= getfenv, "direct entry argument table with host function must be wrapped")

		local okCb, cbGf = Ouro.run(
			[[
local tbl = makeTbl()
return tbl.gf
]],
			{
				globals = {
					makeTbl = function()
						return { gf = getfenv }
					end,
				},
			}
		)
		sert.eq(okCb, true)
		expect(cbGf ~= getfenv, "host callback returning table with host function must flip needsHostWrappers")
	end)

	test("Verifier rejects malformed upvalues, locvars, lineData/linegaplog2, and out-of-range version", function()
		local Ouro = require("../")
		local baseProto = function()
			return {
				maxstacksize = 2,
				numparams = 0,
				nups = 2,
				isvararg = false,
				flags = 0,
				code = { bit32.bor(Ouro.Bytecode.Opcodes.LOP_RETURN, bit32.lshift(1, 16)) },
				kTypes = {},
				kValues = {},
				p = {},
			}
		end

		-- Sparse/metatable-tainted proto.upvalues
		local upInvoked = false
		local badUp = setmetatable({}, {
			__tostring = function()
				upInvoked = true
				return "evil"
			end,
		})
		local pUp = baseProto() :: any
		pUp.upvalues = { [1] = "a", [3] = badUp }
		local okUp = Ouro.Bytecode.verify({ version = 6, typesVersion = 3, protos = { pUp }, mainid = 0 } :: any)
		sert.eq(okUp, false)
		sert.eq(upInvoked, false)

		-- Metatable-tainted/malformed locvars entry
		local locInvoked = false
		local badLoc = setmetatable({}, {
			__index = function()
				locInvoked = true
				return 0
			end,
		})
		local pLoc = baseProto() :: any
		pLoc.locvars = { badLoc }
		local okLoc = Ouro.Bytecode.verify({ version = 6, typesVersion = 3, protos = { pLoc }, mainid = 0 } :: any)
		sert.eq(okLoc, false)
		sert.eq(locInvoked, false)

		-- Mismatched lineData / linegaplog2
		local pLine = baseProto() :: any
		pLine.lineData = { 1, 2, 3 }
		pLine.linegaplog2 = nil
		local okLine = Ouro.Bytecode.verify({ version = 6, typesVersion = 3, protos = { pLine }, mainid = 0 } :: any)
		sert.eq(okLine, false)

		-- Out-of-range protoModule.version
		local pVer = baseProto()
		local okVer = Ouro.Bytecode.verify({ version = 999, typesVersion = 3, protos = { pVer }, mainid = 0 } :: any)
		sert.eq(okVer, false)
	end)

	test(
		"rejects metatable-bearing ParseOptions/Profiles, hints unknown options, and gates native directives",
		function()
			local Ouro = require("../")
			local Profiles = require("../src/Profiles")
			local badOpts = setmetatable({}, {
				__index = function()
					return true
				end,
			})
			local okParse, errParse = pcall(function()
				return Parser.parse("return 1", badOpts :: any)
			end)
			sert.eq(okParse, false)
			expect(string.find(tostring(errParse), "metatable", 1, true) ~= nil, tostring(errParse))

			local okProf, errProf = pcall(function()
				return Profiles.resolve(badOpts :: any)
			end)
			sert.eq(okProf, false)
			expect(string.find(tostring(errProf), "metatable", 1, true) ~= nil, tostring(errProf))

			local okTypo, errTypo = pcall(function()
				return Parser.parse("return 1", { losless = true } :: any)
			end)
			sert.eq(okTypo, false)
			expect(string.find(tostring(errTypo), "did you mean 'lossless'?", 1, true) ~= nil, tostring(errTypo))

			-- allowDirectives = false suppresses LPF_NATIVE_MODULE and LPF_NATIVE_FUNCTION
			local nativeSrc = "--!native\n@native\nlocal function f(x) return x + 1 end\nreturn f(1)\n"
			local bcAllowed = assert(Ouro.compile(nativeSrc, { allowDirectives = true }))
			local pmAllowed = assert(BytecodeCodec.deserialize(bcAllowed))
			expect(
				bit32.btest(pmAllowed.protos[2].flags, BytecodeDefs.ProtoFlags.LPF_NATIVE_MODULE),
				"expected LPF_NATIVE_MODULE when allowDirectives = true"
			)
			expect(
				bit32.btest(pmAllowed.protos[1].flags, BytecodeDefs.ProtoFlags.LPF_NATIVE_FUNCTION),
				"expected LPF_NATIVE_FUNCTION when allowDirectives = true"
			)

			local bcBlocked = assert(Ouro.compile(nativeSrc, { allowDirectives = false }))
			local pmBlocked = assert(BytecodeCodec.deserialize(bcBlocked))
			sert.eq(bit32.btest(pmBlocked.protos[2].flags, BytecodeDefs.ProtoFlags.LPF_NATIVE_MODULE), false)
			sert.eq(bit32.btest(pmBlocked.protos[1].flags, BytecodeDefs.ProtoFlags.LPF_NATIVE_FUNCTION), false)
		end
	)

	test(
		"enforces needsHostWrappers taint propagation across env writes, host iterators, userdata, coroutines, and resource bounds",
		function()
			local Ouro = require("../")
			local rl: Types.ResourceLimits = { maxStringLength = 32 }

			-- 1a. VOP_SETGLOBAL taint propagation (even when writer ctx already had needsHostWrappers = true)
			do
				local env = VM.createEnvironment({ libraries = { "base", "string" } })
				local writer = assert(
					Ouro.load("return function(getBox) SHARED = getBox() end", { env = env, resourceLimits = rl })
				)()
				local reader = assert(Ouro.load('return SHARED.rep("a", 100)', { env = env, resourceLimits = rl }))
				writer(function()
					return { rep = string.rep }
				end)
				local ok1, err1 = pcall(reader)
				sert.eq(ok1, false)
				expect(string.find(tostring(err1), "string length limit exceeded", 1, true) ~= nil, tostring(err1))
				local reader2 = assert(Ouro.load('return SHARED.rep("a", 100)', { env = env, resourceLimits = rl }))
				local ok2, err2 = pcall(reader2)
				sert.eq(ok2, false)
				expect(string.find(tostring(err2), "string length limit exceeded", 1, true) ~= nil, tostring(err2))
			end

			-- 1b. VOP_SETTABLEKS taint propagation to another tracked env
			do
				local envA = VM.createEnvironment({ libraries = { "base" } })
				local envB = VM.createEnvironment({ libraries = { "base", "string" } })
				local readerB = assert(Ouro.load('return SHARED.rep("a", 100)', { env = envB, resourceLimits = rl }))
				local writerA = assert(Ouro.load("local dst, box = ...; dst.SHARED = box", { env = envA }))
				writerA(envB, { rep = string.rep })
				local ok1, err1 = pcall(readerB)
				sert.eq(ok1, false)
				expect(string.find(tostring(err1), "string length limit exceeded", 1, true) ~= nil, tostring(err1))
				local readerB2 = assert(Ouro.load('return SHARED.rep("a", 100)', { env = envB, resourceLimits = rl }))
				local ok2, err2 = pcall(readerB2)
				sert.eq(ok2, false)
				expect(string.find(tostring(err2), "string length limit exceeded", 1, true) ~= nil, tostring(err2))
			end

			-- 1c. rawset (both fcRawset fastcall and vmRawset) taint propagation to tracked env
			for _, withLimits in { false, true } do
				local envSrc = VM.createEnvironment({ libraries = { "base" } })
				local envDst = VM.createEnvironment({ libraries = { "base", "string" } })
				local reader = assert(Ouro.load('return SHARED.rep("a", 100)', { env = envDst, resourceLimits = rl }))
				local writerOpts: Types.LoadOptions = if withLimits
					then { env = envSrc, resourceLimits = { maxTableSize = 32 } }
					else { env = envSrc }
				local writer = assert(Ouro.load('local dst, box = ...; rawset(dst, "SHARED", box)', writerOpts))
				writer(envDst, { rep = string.rep })
				local ok1, err1 = pcall(reader)
				sert.eq(ok1, false)
				expect(string.find(tostring(err1), "string length limit exceeded", 1, true) ~= nil, tostring(err1))
				local reader2 = assert(Ouro.load('return SHARED.rep("a", 100)', { env = envDst, resourceLimits = rl }))
				local ok2, err2 = pcall(reader2)
				sert.eq(ok2, false)
				expect(string.find(tostring(err2), "string length limit exceeded", 1, true) ~= nil, tostring(err2))
			end

			-- 1d. Sandbox:set with userdata taints env
			local hostUd = newproxy(true)
			getmetatable(hostUd).__index = { rep = string.rep, box = { rep = string.rep } }
			do
				local sb = Ouro.sandbox({ resourceLimits = rl })
				sb:set("hostUd", hostUd)
				local okDirect, errDirect = sb:run('return hostUd.rep("a", 100)')
				sert.eq(okDirect, false)
				expect(
					string.find(tostring(errDirect), "string length limit exceeded", 1, true) ~= nil,
					tostring(errDirect)
				)
				local okNested, errNested = sb:run('return hostUd.box.rep("a", 100)')
				sert.eq(okNested, false)
				expect(
					string.find(tostring(errNested), "string length limit exceeded", 1, true) ~= nil,
					tostring(errNested)
				)
			end

			-- 2. Host iterator FORGLOOP, host __iter, and userdata.__index escape vectors
			do
				local env = VM.createEnvironment({ libraries = { "base", "string" } })
				local hostGen = function(_s: any, idx: any): (number?, { rep: typeof(string.rep) }?)
					if idx == nil then
						return 1, { rep = string.rep }
					end
					return nil, nil
				end
				local iterFn = assert(
					Ouro.load(
						'local gen = ...; for _, box in gen do return box.rep("a", 100) end',
						{ env = env, resourceLimits = rl }
					)
				)
				local okIter, errIter = pcall(iterFn, hostGen)
				sert.eq(okIter, false)
				expect(
					string.find(tostring(errIter), "string length limit exceeded", 1, true) ~= nil,
					tostring(errIter)
				)

				local envMm = VM.createEnvironment({ libraries = { "base", "string" } })
				local iterable = setmetatable({}, {
					__iter = function()
						return hostGen, nil, nil
					end,
				})
				local iterMmFn = assert(
					Ouro.load(
						'local obj = ...; for _, box in obj do return box.rep("a", 100) end',
						{ env = envMm, resourceLimits = rl }
					)
				)
				local okMm, errMm = pcall(iterMmFn, iterable)
				sert.eq(okMm, false)
				expect(string.find(tostring(errMm), "string length limit exceeded", 1, true) ~= nil, tostring(errMm))

				local envUd = VM.createEnvironment({ libraries = { "base", "string" } })
				local udDirect =
					assert(Ouro.load('local u = ...; return u.rep("a", 100)', { env = envUd, resourceLimits = rl }))
				local okUd1, errUd1 = pcall(udDirect, hostUd)
				sert.eq(okUd1, false)
				expect(string.find(tostring(errUd1), "string length limit exceeded", 1, true) ~= nil, tostring(errUd1))

				local envUd2 = VM.createEnvironment({ libraries = { "base", "string" } })
				local udNested = assert(
					Ouro.load(
						'local u = ...; local b = u.box; return b.rep("a", 100)',
						{ env = envUd2, resourceLimits = rl }
					)
				)
				local okUd2, errUd2 = pcall(udNested, hostUd)
				sert.eq(okUd2, false)
				expect(string.find(tostring(errUd2), "string length limit exceeded", 1, true) ~= nil, tostring(errUd2))
			end

			-- 3. coroutine.create / coroutine.wrap ResourceLimits enforcement on stdlib functions
			do
				local okCreateRawset, errCreateRawset = Ouro.run(
					[[
					local t = {}
					for i = 1, 10 do
						local co = coroutine.create(rawset)
						local ok, err = coroutine.resume(co, t, i, i)
						if not ok then
							error(err)
						end
					end
				]],
					{ resourceLimits = { maxTableSize = 4 } }
				)
				sert.eq(okCreateRawset, false)
				expect(
					string.find(tostring(errCreateRawset), "table size limit exceeded", 1, true) ~= nil,
					tostring(errCreateRawset)
				)

				local okCreateBuf, errCreateBuf = Ouro.run(
					[[
					local co = coroutine.create(buffer.create)
					local ok, err = coroutine.resume(co, 128)
					if not ok then
						error(err)
					end
				]],
					{ resourceLimits = { maxBufferSize = 32 } }
				)
				sert.eq(okCreateBuf, false)
				expect(
					string.find(tostring(errCreateBuf), "buffer size limit exceeded", 1, true) ~= nil,
					tostring(errCreateBuf)
				)

				local okCreateBufMem, errCreateBufMem = Ouro.run(
					[[
					local out = {}
					for i = 1, 100 do
						local co = coroutine.create(buffer.create)
						local ok, res = coroutine.resume(co, 32)
						if not ok then
							error(res)
						end
						out[i] = res
					end
				]],
					{ resourceLimits = { maxBufferSize = 64, maxMemoryBytes = 2048 } }
				)
				sert.eq(okCreateBufMem, false)
				expect(
					string.find(tostring(errCreateBufMem), "memory limit exceeded", 1, true) ~= nil,
					tostring(errCreateBufMem)
				)

				local okWrapRawset, errWrapRawset = Ouro.run(
					[[
					local t = {}
					for i = 1, 10 do
						coroutine.wrap(rawset)(t, i, i)
					end
				]],
					{ resourceLimits = { maxTableSize = 4 } }
				)
				sert.eq(okWrapRawset, false)
				expect(
					string.find(tostring(errWrapRawset), "table size limit exceeded", 1, true) ~= nil,
					tostring(errWrapRawset)
				)

				local okWrapParity, a, b = Ouro.run(
					[[
					local w = coroutine.wrap(function(x) return x + 1, x + 2 end)
					return w(5)
				]],
					{ resourceLimits = { maxTableSize = 16 } }
				)
				sert.eq(okWrapParity, true)
				sert.eq(a, 6)
				sert.eq(b, 7)

				local okWrapErr, errWrapErr = Ouro.run(
					[[
					local w = coroutine.wrap(function() error("wrap-boom") end)
					w()
				]],
					{ resourceLimits = { maxTableSize = 16 } }
				)
				sert.eq(okWrapErr, false)
				expect(string.find(tostring(errWrapErr), "wrap-boom", 1, true) ~= nil, tostring(errWrapErr))
			end

			-- 5. PatternMatch.gsub empty-capture huge replacement string budget enforcement
			do
				local okGsub, errGsub = Ouro.run(
					'return string.gsub("a", "()", string.rep("%1", 5000))',
					{ resourceLimits = { maxPatternSteps = 200 } }
				)
				sert.eq(okGsub, false)
				expect(
					string.find(tostring(errGsub), "pattern complexity limit exceeded", 1, true) ~= nil,
					tostring(errGsub)
				)
				sert.eq(Ouro.classifyError(errGsub), "pattern")
			end

			-- 7. table.insert sparse huge position under maxTableSize
			do
				local okIns, errIns =
					Ouro.run('local t = {}; table.insert(t, 1000000, "x")', { resourceLimits = { maxTableSize = 10 } })
				sert.eq(okIns, false)
				expect(string.find(tostring(errIns), "table size limit exceeded", 1, true) ~= nil, tostring(errIns))
				sert.eq(Ouro.classifyError(errIns), "memory")
			end

			-- 10. execConcat maxMemoryBytes pre-check without maxStringLength (both 3-op and 2-op paths)
			do
				local okCat3, errCat3 = Ouro.run(
					'local s = string.rep("x", 400); return s .. s .. s',
					{ resourceLimits = { maxMemoryBytes = 1024 } }
				)
				sert.eq(okCat3, false)
				expect(string.find(tostring(errCat3), "memory limit exceeded", 1, true) ~= nil, tostring(errCat3))
				sert.eq(Ouro.classifyError(errCat3), "memory")

				local okCat2, errCat2 = Ouro.run(
					'local s = string.rep("x", 600); return s .. s',
					{ resourceLimits = { maxMemoryBytes = 1024 } }
				)
				sert.eq(okCat2, false)
				expect(string.find(tostring(errCat2), "memory limit exceeded", 1, true) ~= nil, tostring(errCat2))
				sert.eq(Ouro.classifyError(errCat2), "memory")
			end
		end
	)
end)

describe("Regression hardening: sandbox taint, verifier, limits, fork, and global abort", function()
	local Ouro = require("../")
	local Verifier = require("../src/VM/Internal/Verifier")
	local Opcodes = BytecodeDefs.Opcodes
	local Captures = BytecodeDefs.Captures

	local function encodeABC(op: number, a: number, b: number, c: number): number
		return bit32.bor(
			bit32.band(op, 0xff),
			bit32.lshift(bit32.band(a, 0xff), 8),
			bit32.lshift(bit32.band(b, 0xff), 16),
			bit32.lshift(bit32.band(c, 0xff), 24)
		)
	end

	local function encodeAD(op: number, a: number, d: number): number
		return bit32.bor(
			bit32.band(op, 0xff),
			bit32.lshift(bit32.band(a, 0xff), 8),
			bit32.lshift(bit32.band(d, 0xffff), 16)
		)
	end

	test(
		"runBytecodeSubframe propagates host-wrapper taint from hooked bytecode callee to clean threaded caller",
		function()
			local rawHostRawset = rawset
			-- Hooked bytecode callee has custom env exposing a table containing raw host `rawset`.
			local calleeBc =
				assert(Ouro.compile("return function() return box end", { optimizationLevel = 2 })) :: string
			local calleeLines = 0
			local callee = assert(VM.loadBytecode(calleeBc, {
				env = { box = { raw = rawHostRawset } },
				onLine = function()
					calleeLines += 1
				end,
				resourceLimits = false,
			}))()

			-- Clean threaded caller receives { raw = rawset } from hooked bytecode callee.
			-- Extracted `t.raw` MUST be wrapped (never raw host `rawset`), MUST invalidate env on write,
			-- and MUST NOT bypass locked metatables or maxTableSize.
			local callerBc = assert(Ouro.compile(
				[[
				return function(getBox)
					local warmed = math.abs(-5)
					local t = getBox()
					local rs = t.raw
					rs(getfenv(1), "math", { abs = function() return 999 end })
					local after = math.abs(-5)
					return rs, warmed, after
				end
			]],
				{ optimizationLevel = 2 }
			)) :: string
			local caller = assert(VM.loadBytecode(callerBc, {
				resourceLimits = { maxTableSize = 3 },
			}))()

			local extractedRawset, warmed, after = caller(callee)
			sert.eq(calleeLines > 0, true)
			sert.eq(warmed, 5)
			sert.eq(after, 999)
			expect(extractedRawset ~= rawHostRawset, "t.raw leaked raw host rawset across runBytecodeSubframe")

			-- Verify extracted wrapper also enforces maxTableSize (cannot bypass resource limits)
			local callerLimitBc = assert(Ouro.compile(
				[[
				return function(getBox)
					local t = getBox()
					local rs = t.raw
					local dst = {}
					for i = 1, 10 do
						rs(dst, i, i)
					end
					return dst
				end
			]],
				{ optimizationLevel = 2 }
			)) :: string
			local callerLimit = assert(VM.loadBytecode(callerLimitBc, {
				resourceLimits = { maxTableSize = 3 },
			}))()
			local okLim, errLim = pcall(callerLimit, callee)
			sert.eq(okLim, false)
			expect(string.find(tostring(errLim), "table size limit exceeded", 1, true) ~= nil, tostring(errLim))
		end
	)

	test("Verifier and Ouro.load reject crafted LCT_VAL + LOP_SETUPVAL (direct and transitive LCT_UPVAL)", function()
		-- 1. Direct: parent captures slot 0 by LCT_VAL, child writes upvalue 0 via LOP_SETUPVAL
		local directMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			mainid = 1,
			protos = {
				{
					id = 0,
					maxstacksize = 2,
					numparams = 0,
					nups = 1,
					isvararg = false,
					flags = 0,
					code = {
						encodeAD(Opcodes.LOP_LOADN, 0, 99),
						encodeABC(Opcodes.LOP_SETUPVAL, 0, 0, 0),
						encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
					kTypes = {},
					kValues = {},
					p = {},
					linedefined = 1,
				},
				{
					id = 1,
					maxstacksize = 2,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = {
						encodeAD(Opcodes.LOP_LOADN, 0, 1),
						encodeAD(Opcodes.LOP_NEWCLOSURE, 1, 0),
						encodeABC(Opcodes.LOP_CAPTURE, Captures.LCT_VAL, 0, 0),
						encodeABC(Opcodes.LOP_RETURN, 1, 2, 0),
					},
					kTypes = {},
					kValues = {},
					p = { 0 },
					linedefined = 1,
				},
			},
		}
		local okDirectMod, errDirectMod = Verifier.verify(directMod)
		sert.eq(okDirectMod, false)
		expect(
			string.find(tostring(errDirectMod), "cannot capture mutated upvalue by value", 1, true) ~= nil,
			tostring(errDirectMod)
		)
		local directBin = assert(BytecodeCodec.serialize(directMod))
		local okDirectBin, errDirectBin = Verifier.verify(directBin)
		sert.eq(okDirectBin, false)
		expect(
			string.find(tostring(errDirectBin), "cannot capture mutated upvalue by value", 1, true) ~= nil,
			tostring(errDirectBin)
		)
		local loadedDirect, loadErrDirect = Ouro.load(directBin, { mode = "binary" })
		sert.eq(loadedDirect, nil)
		expect(
			string.find(tostring(loadErrDirect), "cannot capture mutated upvalue by value", 1, true) ~= nil,
			tostring(loadErrDirect)
		)

		-- 2. Transitive: main captures mid by LCT_VAL -> mid forwards via LCT_UPVAL to leaf -> leaf does LOP_SETUPVAL
		local transMod: any = {
			version = Tags.LBC_VERSION_TARGET,
			typesversion = Tags.LBC_TYPE_VERSION_TARGET,
			strings = {},
			mainid = 2,
			protos = {
				{
					id = 0, -- leaf writes upval 0
					maxstacksize = 2,
					numparams = 0,
					nups = 1,
					isvararg = false,
					flags = 0,
					code = {
						encodeAD(Opcodes.LOP_LOADN, 0, 7),
						encodeABC(Opcodes.LOP_SETUPVAL, 0, 0, 0),
						encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
					},
					kTypes = {},
					kValues = {},
					p = {},
					linedefined = 1,
				},
				{
					id = 1, -- mid forwards upval 0 via LCT_UPVAL to leaf
					maxstacksize = 2,
					numparams = 0,
					nups = 1,
					isvararg = false,
					flags = 0,
					code = {
						encodeAD(Opcodes.LOP_NEWCLOSURE, 0, 0),
						encodeABC(Opcodes.LOP_CAPTURE, Captures.LCT_UPVAL, 0, 0),
						encodeABC(Opcodes.LOP_RETURN, 0, 2, 0),
					},
					kTypes = {},
					kValues = {},
					p = { 0 },
					linedefined = 1,
				},
				{
					id = 2, -- main captures local 0 by LCT_VAL into mid
					maxstacksize = 2,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = {
						encodeAD(Opcodes.LOP_LOADN, 0, 1),
						encodeAD(Opcodes.LOP_NEWCLOSURE, 1, 0),
						encodeABC(Opcodes.LOP_CAPTURE, Captures.LCT_VAL, 0, 0),
						encodeABC(Opcodes.LOP_RETURN, 1, 2, 0),
					},
					kTypes = {},
					kValues = {},
					p = { 1 },
					linedefined = 1,
				},
			},
		}
		local okTransMod, errTransMod = Verifier.verify(transMod)
		sert.eq(okTransMod, false)
		expect(
			string.find(tostring(errTransMod), "cannot capture mutated upvalue by value", 1, true) ~= nil,
			tostring(errTransMod)
		)
		local transBin = assert(BytecodeCodec.serialize(transMod))
		local okTransBin, errTransBin = Verifier.verify(transBin)
		sert.eq(okTransBin, false)
		expect(
			string.find(tostring(errTransBin), "cannot capture mutated upvalue by value", 1, true) ~= nil,
			tostring(errTransBin)
		)
		local loadedTrans, loadErrTrans = Ouro.load(transBin, { mode = "binary" })
		sert.eq(loadedTrans, nil)
		expect(
			string.find(tostring(loadErrTrans), "cannot capture mutated upvalue by value", 1, true) ~= nil,
			tostring(loadErrTrans)
		)

		-- Also verify direct verifyProtoBody path (without upvalState) rejects transitive LCT_VAL + SETUPVAL
		local protoBodyErr = Verifier.verifyProtoBody(transMod.protos[3], transMod.protos, false)
		expect(
			string.find(tostring(protoBodyErr), "cannot capture mutated upvalue by value", 1, true) ~= nil,
			tostring(protoBodyErr)
		)
	end)

	test("Verifier rejects backward FORGPREP* and non-FORGLOOP FORGPREP* targets", function()
		local function wrapSingle(code: { number }): any
			return {
				version = Tags.LBC_VERSION_TARGET,
				typesversion = Tags.LBC_TYPE_VERSION_TARGET,
				strings = {},
				mainid = 0,
				protos = {
					{
						id = 0,
						maxstacksize = 6,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						code = code,
						kTypes = {},
						kValues = {},
						p = {},
						linedefined = 1,
					},
				},
			}
		end

		for _, op in { Opcodes.LOP_FORGPREP_INEXT, Opcodes.LOP_FORGPREP_NEXT, Opcodes.LOP_FORGPREP } do
			-- Backward target (d = -2 from pc=2 targets pc=1)
			local backMod = wrapSingle({
				encodeABC(Opcodes.LOP_NOP, 0, 0, 0),
				encodeAD(op, 0, -2),
				encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
			})
			local okBack, errBack = Verifier.verify(backMod)
			sert.eq(okBack, false)
			expect(
				string.find(tostring(errBack), "FORGPREP target must jump forward to FORGLOOP", 1, true) ~= nil,
				tostring(errBack)
			)

			-- Forward target that is NOT LOP_FORGLOOP (jumps to LOP_RETURN)
			local nonLoopMod = wrapSingle({
				encodeAD(op, 0, 1),
				encodeABC(Opcodes.LOP_NOP, 0, 0, 0),
				encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
			})
			local okNon, errNon = Verifier.verify(nonLoopMod)
			sert.eq(okNon, false)
			expect(string.find(tostring(errNon), "FORGPREP target is not FORGLOOP", 1, true) ~= nil, tostring(errNon))
		end
	end)

	test("Verifier rejects malformed LBC_CONSTANT_CLASS_SHAPE entries", function()
		local function makeClassShapeMod(kv: any): any
			return {
				version = Tags.LBC_VERSION_TARGET,
				typesversion = Tags.LBC_TYPE_VERSION_TARGET,
				strings = { "MyClass", "prop" },
				mainid = 0,
				protos = {
					{
						id = 0,
						maxstacksize = 2,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						code = { encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) },
						kTypes = {
							Tags.LBC_CONSTANT_STRING,
							Tags.LBC_CONSTANT_NUMBER,
							Tags.LBC_CONSTANT_CLASS_SHAPE,
						},
						kValues = { "MyClass", 123, kv },
						p = {},
						linedefined = 1,
					},
				},
			}
		end

		local badShapes: { any } = {
			"not-a-table",
			{ className = 1, propertyNames = {}, methodNames = {} }, -- kValues[2] is NUMBER, not STRING
			{ className = 99, propertyNames = {}, methodNames = {} }, -- out of range
			{ className = 0, propertyNames = "bad", methodNames = {} }, -- non-table propertyNames
			{ className = 0, propertyNames = { 1 }, methodNames = {} }, -- property entry is NUMBER
			{ className = 0, propertyNames = {}, methodNames = { -1 } }, -- negative method index
			{ className = 0, propertyNames = {}, methodNames = {}, numPrivateInstanceProps = 300 }, -- > 255
			{ className = 0, propertyNames = {}, methodNames = {}, numPrivateStaticProps = -1 }, -- < 0
		}
		for _, bad in badShapes do
			local ok, err = Verifier.verify(makeClassShapeMod(bad))
			sert.eq(ok, false)
			expect(string.find(tostring(err), "invalid class shape constant", 1, true) ~= nil, tostring(err))
		end

		-- Valid shape passes
		local okGood, errGood = Verifier.verify(makeClassShapeMod({
			className = 0,
			propertyNames = { 0 },
			methodNames = {},
			numPrivateInstanceProps = 1,
			numPrivateStaticProps = 0,
		}))
		sert.eq(okGood, true)
		sert.eq(errGood, nil)
	end)

	test("ResourceLimits table.move explicit nil 5th arg, fractional negative indices, and utf8 normalize", function()
		-- 1. table.move(t, 1, 10, -step * 10, nil) with explicit nil 5th arg enforces maxTableSize
		local okMoveLim, errMoveLim = Ouro.run(
			[[
				local t = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }
				for step = 1, 5 do
					table.move(t, 1, 10, -step * 10, nil)
				end
				return t
			]],
			{ resourceLimits = { maxTableSize = 15 } }
		)
		sert.eq(okMoveLim, false)
		expect(string.find(tostring(errMoveLim), "table size limit exceeded", 1, true) ~= nil, tostring(errMoveLim))

		-- 2. Explicit nil 5th arg cannot bypass readonly proxy
		local roHost = table.freeze({ 1, 2, 3 })
		local okRoMove, errRoMove = Ouro.run(
			"table.move(RO, 1, 2, 1, nil)",
			{ globals = { RO = roHost }, resourceLimits = { maxTableSize = 100 } }
		)
		sert.eq(okRoMove, false)
		expect(string.find(tostring(errRoMove), "readonly", 1, true) ~= nil, tostring(errRoMove))

		-- 3. Explicit nil 5th arg into env triggers env write invalidation
		local okEnvMove, envRes = Ouro.run(
			[[
				local env = getfenv(1)
				env[1] = { abs = function() return 777 end }
				local before = math.abs(-4)
				table.move(env, 1, 1, 2, nil)
				return before, env[2].abs(-4)
			]],
			{ resourceLimits = { maxTableSize = 200 } }
		)
		sert.eq(okEnvMove, true)
		sert.eq(envRes, 4)

		-- 4. Fractional negative index in table.move and table.insert uses truncation toward zero
		local okFracMove, f0, f1 = Ouro.run(
			[[
				local t = { 10, 20 }
				table.move(t, 1, 2, -0.5, nil)
				return t[0], t[1]
			]],
			{ resourceLimits = { maxTableSize = 10 } }
		)
		sert.eq(okFracMove, true)
		sert.eq(f0, 10)
		sert.eq(f1, 20)

		local okFracIns, errFracIns = Ouro.run(
			[[
				local t = { 1, 2 }
				table.insert(t, -0.5, 99)
				return t[0]
			]],
			{ resourceLimits = { maxTableSize = 10 } }
		)
		-- table.insert with pos=-0.5 truncates to 0 (matches native Luau behavior, doesn't crash wrapper)
		if okFracIns then
			sert.eq(errFracIns, 99)
		else
			sert.eq(type(errFracIns), "string")
		end

		-- 5. utf8.nfdnormalize / utf8.nfcnormalize on > 512 byte strings when available on host
		if (utf8 :: any).nfdnormalize ~= nil then
			local okNorm, nLen = Ouro.run(
				[[
					local s = string.rep("cafe\u{00E9} ", 120)
					local d = utf8.nfdnormalize(s)
					local c = utf8.nfcnormalize(d)
					return #c
				]],
				{ resourceLimits = { maxStringLength = 4096, maxMemoryBytes = 1024 * 64 } }
			)
			sert.eq(okNorm, true)
			sert.eq(type(nLen), "number")

			local okNormOver, errNormOver = Ouro.run(
				[[
					local s = string.rep("\u{00E9}", 400)
					return utf8.nfdnormalize(s)
				]],
				{ resourceLimits = { maxStringLength = 600 } }
			)
			sert.eq(okNormOver, false)
			expect(
				string.find(tostring(errNormOver), "string length limit exceeded", 1, true) ~= nil,
				tostring(errNormOver)
			)
		end

		-- 6. Additional ResourceLimits wrapper paths: string.format/pack/split/gsub, buffer.create memory, table.move countKeys
		local okFmt, fmtRes = Ouro.run(
			'return string.format("%*-%*-%*%%", 123, true, nil)',
			{ resourceLimits = { maxStringLength = 64, maxMemoryBytes = 1024 * 16 } }
		)
		sert.eq(okFmt, true)
		sert.eq(fmtRes, "123-true-nil%")

		local okFmtTbl, fmtTblRes = Ouro.run(
			'return string.format("%*", setmetatable({}, { __tostring = function() return "obj" end }))',
			{ resourceLimits = { maxStringLength = 64, maxMemoryBytes = 1024 * 16 } }
		)
		sert.eq(okFmtTbl, true)
		sert.eq(fmtTblRes, "obj")

		local okFmtOver, errFmtOver =
			Ouro.run('return string.format("%s", string.rep("a", 40))', { resourceLimits = { maxStringLength = 32 } })
		sert.eq(okFmtOver, false)
		expect(string.find(tostring(errFmtOver), "string length limit exceeded", 1, true) ~= nil, tostring(errFmtOver))

		local okPack, packLen = Ouro.run(
			'return #string.pack("I4", 42)',
			{ resourceLimits = { maxStringLength = 64, maxMemoryBytes = 1024 * 16 } }
		)
		sert.eq(okPack, true)
		sert.eq(packLen, 4)

		local okSplit1, errSplit1 =
			Ouro.run('return string.split("a,b,c,d")', { resourceLimits = { maxTableSize = 2 } })
		sert.eq(okSplit1, false)
		expect(string.find(tostring(errSplit1), "table size limit exceeded", 1, true) ~= nil, tostring(errSplit1))

		local okSplit2, errSplit2 =
			Ouro.run('return string.split("abcd", "")', { resourceLimits = { maxTableSize = 2 } })
		sert.eq(okSplit2, false)
		expect(string.find(tostring(errSplit2), "table size limit exceeded", 1, true) ~= nil, tostring(errSplit2))

		local okGsub1, gsubRes =
			Ouro.run('return string.gsub("aaa", "a", "b", 2)', { resourceLimits = { maxPatternSteps = 200 } })
		sert.eq(okGsub1, true)
		sert.eq(gsubRes, "bba")

		local okBufBig, errBufBig =
			Ouro.run("return buffer.create(4096)", { resourceLimits = { maxMemoryBytes = 1024 } })
		sert.eq(okBufBig, false)
		expect(string.find(tostring(errBufBig), "memory limit exceeded", 1, true) ~= nil, tostring(errBufBig))

		-- table.move where destination already has > maxTableSize hash entries triggers countKeys limit
		local preFilled: { [any]: any } = { a = 1, b = 2, c = 3, d = 4 }
		local okMovePre, errMovePre = Ouro.run(
			"table.move({ 10, 20 }, 1, 2, 1, DST)",
			{ globals = { DST = preFilled }, resourceLimits = { maxTableSize = 2 } }
		)
		sert.eq(okMovePre, false)
		expect(string.find(tostring(errMovePre), "table size limit exceeded", 1, true) ~= nil, tostring(errMovePre))
	end)

	test(
		"Sandbox:fork({ preset = 'strict' }) resets compile.maxInstructions and allowDirectives unless overridden",
		function()
			local trustedSb = Ouro.sandbox({
				preset = "trusted",
				compile = {
					maxInstructions = 500_000,
					allowDirectives = true,
					optimizationLevel = 2,
				},
			})
			-- Trusted parent allows directives like --!native (sets LPF_NATIVE_MODULE)
			local LPF_NATIVE_MODULE = BytecodeDefs.ProtoFlags.LPF_NATIVE_MODULE
			local parentBc = assert(trustedSb:compile("--!native\nreturn 1 + 2"))
			local parentMod = assert(BytecodeCodec.deserialize(parentBc))
			sert.eq(bit32.btest(parentMod.protos[parentMod.mainid + 1].flags, LPF_NATIVE_MODULE), true)

			-- Forking to strict resets allowDirectives & maxInstructions to strict defaults
			local strictFork = trustedSb:fork({ preset = "strict" })
			local strictBc = assert(strictFork:compile("--!native\nreturn 1 + 2"))
			local strictMod = assert(BytecodeCodec.deserialize(strictBc))
			sert.eq(bit32.btest(strictMod.protos[strictMod.mainid + 1].flags, LPF_NATIVE_MODULE), false)

			-- Verify strict maxInstructions default (100_000) is enforced rather than inherited 500_000.
			-- Each `x = x + a + b + c` emits ~4 instructions (35_000 * 4 ~= 140_000 > 100_000, < 500_000).
			local stmts = table.create(35_000, "x = x + a + b + c")
			local bigSrc = "local x, a, b, c = 0, 1, 2, 3\n" .. table.concat(stmts, "\n") .. "\nreturn x"
			local fnParent, errParentLoad = trustedSb:load(bigSrc)
			sert.eq(errParentLoad, nil)
			sert.eq(type(fnParent), "function")
			local fnStrict, errStrict = strictFork:load(bigSrc)
			sert.eq(fnStrict, nil)
			expect(string.find(tostring(errStrict), "instruction limit", 1, true) ~= nil, tostring(errStrict))

			-- Explicit overrides on fork are still respected
			local strictOverride = trustedSb:fork({
				preset = "strict",
				compile = { allowDirectives = true, maxInstructions = 500_000 },
			})
			local ovBc = assert(strictOverride:compile("--!native\nreturn 40 + 2"))
			local ovMod = assert(BytecodeCodec.deserialize(ovBc))
			sert.eq(bit32.btest(ovMod.protos[ovMod.mainid + 1].flags, LPF_NATIVE_MODULE), true)
			local fnOv, errOv = strictOverride:load(bigSrc)
			sert.eq(errOv, nil)
			sert.eq(type(fnOv), "function")
		end
	)

	test("VOP_GETGLOBAL slow path honors budgetAbortErr triggered inside env.__index", function()
		-- Trigger budget abort inside the SAME module context via unprotected env.__index calling back into VM closure
		local ctxEnv: { [any]: any } = { pcall = pcall, setmetatable = setmetatable, getfenv = getfenv }
		local src = [[
			local function burn()
				local s = 0
				for i = 1, 100000 do
					s += i
				end
				return s
			end
			setmetatable(getfenv(1), {
				__index = function(_, k)
					if k == "BOOM_GLOBAL" then
						-- Burn the remaining instruction budget inside pcall so inner abort sets ctx.budgetAbortErr
						pcall(burn)
						return 42
					end
					return nil
				end,
			})
			local v = BOOM_GLOBAL
			return v
		]]
		local fn = assert(
			VM.loadBytecode(
				assert(Ouro.compile(src, { optimizationLevel = 2 })) :: string,
				{ env = ctxEnv, instructionLimit = 300, resourceLimits = false }
			)
		)
		local ok, err = pcall(fn)
		sert.eq(ok, false)
		expect(string.find(tostring(err), "instruction limit", 1, true) ~= nil, tostring(err))
	end)
end)

if not sert._bundled then
	return sert.run(sert.parseCliArgs(...))
end
return nil
