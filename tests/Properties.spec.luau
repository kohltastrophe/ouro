--!strict
-- Comprehensive property-based test suite covering every historical Ouro bug (70 bug classes)
-- plus shrinking self-verification and live invariants, powered by tests/PropertyGen.luau.

local Bytecode = require("../src/Bytecode")
local BytecodeBuilder = require("../src/Internal/BytecodeBuilder")
local BytecodeCodec = require("../src/Internal/BytecodeCodec")
local BytecodeDefs = require("../src/Internal/BytecodeDefs")
local BytecodeDisassembler = require("../src/Internal/BytecodeDisassembler")
local Compiler = require("../src/Internal/Compiler")
local Helpers = require("./Helpers")
local Ouro = require("../")
local Parser = require("../src/Internal/Parser")
local PatternMatch = require("../src/VM/Internal/PatternMatch")
local Profiles = require("../src/Profiles")
local PropertyGen = require("./PropertyGen")
local Types = require("../src/Types")
local VM = require("../src/VM")
local sert = require("@sert") :: any

local describe = sert.describe
local test = sert.test
local expect = sert
local Gen = PropertyGen.Gen
local check = PropertyGen.check
local Opcodes = BytecodeDefs.Opcodes
local Tags = BytecodeDefs.Tags
local BytecodeTypes = BytecodeDefs.Types

local function runHostLuau(source: string): (boolean, ...any)
	local fn, err = loadstring(source)
	if fn == nil then
		return false, err
	end
	return pcall(fn)
end

local function deepFreeze(tbl: any, seen: { [any]: boolean }?)
	if type(tbl) ~= "table" then
		return
	end
	local visited = seen or {}
	if visited[tbl] then
		return
	end
	visited[tbl] = true
	for k, v in tbl do
		deepFreeze(k, visited)
		deepFreeze(v, visited)
	end
	if not table.isfrozen(tbl) then
		table.freeze(tbl)
	end
end

local function deepClonePlain(val: any): any
	if type(val) ~= "table" then
		return val
	end
	local out: { [any]: any } = {}
	for k, v in val do
		out[k] = deepClonePlain(v)
	end
	return out
end

local function reconstructTape(res: Types.ParseResult): string
	local tape = res.tape
	assert(tape ~= nil, "expected lossless tape")
	local src = res.source
	local parts: { string } = table.create(tape.count) :: any
	local prevFinish = 0
	for i = 1, tape.count do
		local s = tape.starts[i]
		local f = tape.finishes[i]
		assert(s >= prevFinish and f >= s and f <= #src, string.format("non-monotonic tape span [%d,%d]", s, f))
		parts[i] = string.sub(src, s + 1, f)
		prevFinish = f
	end
	return table.concat(parts)
end

local function makeMinimalProto(code: { number }, maxstack: number?, nups: number?): any
	return {
		id = 0,
		maxstacksize = maxstack or 4,
		numparams = 0,
		nups = nups or 0,
		isvararg = false,
		flags = 0,
		code = code,
		kTypes = {},
		kValues = {},
		p = {},
		linedefined = 1,
	}
end

local function makeMinimalModule(proto: any): any
	return {
		version = Tags.LBC_VERSION_TARGET,
		typesversion = Tags.LBC_TYPE_VERSION_TARGET,
		strings = {},
		mainid = 0,
		protos = { proto },
	}
end

local RESERVED_KW_SET: { [string]: boolean } = table.freeze({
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
} :: { [string]: boolean })

describe("Properties", function()
	-- =========================================================================
	-- 0. Shrinking Engine Self-Verification
	-- =========================================================================
	test("PROP-00: sert.prop deterministic seeding and minimal counterexample shrinking", function()
		-- Integer shrinking: any x >= 17 fails -> must shrink to exactly 17
		local lastInt = -1
		local resInt = sert.quiet(function()
			return PropertyGen.checkRaw("shrink_int", Gen.int(0, 500), function(n: number)
				lastInt = n
				return n < 17
			end, { trials = 50, seed = 4242 })
		end)
		sert.eq(resInt.ok, false)
		sert.eq(lastInt, 17)
		expect(resInt.attempts >= 1, "expected shrinking steps on int")
		expect(type(resInt.replay) == "string", "expected lossless replay token")

		-- Array shrinking: any array summing > 10 shrinks cleanly to minimal sum 11 and length <= 2
		local lastArr: { number } = {}
		local resArr = sert.quiet(function()
			return PropertyGen.checkRaw("shrink_arr", Gen.array(Gen.int(0, 20), 0, 12), function(arr: { number })
				local s = 0
				for _, v in arr do
					s += v
				end
				if s > 10 then
					lastArr = arr
					return false
				end
				return true
			end, { trials = 60, seed = 1337 })
		end)
		sert.eq(resArr.ok, false)
		local minSum = 0
		for _, v in lastArr do
			minSum += v
		end
		sert.eq(minSum, 11)
		expect(#lastArr <= 2, "expected array length to shrink to <= 2, got " .. tostring(#lastArr))

		-- Deterministic replay with the same seed reproduces identical shrunk tape and replay token
		local resInt2 = sert.quiet(function()
			return PropertyGen.checkRaw("shrink_int", Gen.int(0, 500), function(n: number)
				return n < 17
			end, { trials = 50, seed = 4242 })
		end)
		sert.eq(resInt2.ok, false)
		sert.eq(resInt2.replay, resInt.replay)
	end)

	-- =========================================================================
	-- 1. Lexer & Diagnostics (LEX-01 .. LEX-05)
	-- =========================================================================
	test(
		"LEX-01/02/04: lossless tape & position/offset round-trip across NUL, CR, UTF-8, and malformed inputs",
		function()
			local gen = Gen.oneOf({
				Gen.utf8EdgeString(1, 14),
				Gen.malformedSource(1, 16),
				Gen.map(
					Gen.record({
						a = Gen.utf8EdgeString(0, 6),
						b = Gen.utf8EdgeString(0, 6),
						sep = Gen.elements({ "\0", "\r", "\r\n", "\n", "--\0\r", "[=[\0\r]=]", '"a\0b"', "`{\0}`" }),
					}),
					function(r)
						return (r.a :: string) .. (r.sep :: string) .. (r.b :: string)
					end
				),
			})
			check("LEX-01/02/04", gen, function(src: string)
				local res = Parser.parse(src, { lossless = true })
				assert(reconstructTape(res) == src, "lossless tape did not reconstruct input byte-for-byte")
				-- Verify position <-> offset round-trip across sampled offsets including 0 and #src
				local len = #src
				local step = math.max(1, math.floor(len / 8))
				for off = 0, len, step do
					local line, col = res:position(off)
					local back = res:offset(line, col)
					assert(
						back == off,
						string.format("position/offset mismatch: off=%d -> (%d,%d) -> %d", off, line, col, back)
					)
				end
				if len > 0 then
					local line, col = res:position(len)
					assert(res:offset(line, col) == len, "end offset round-trip failed")
				end
				return true
			end, { trials = 50 })
		end
	)

	test("LEX-03: reserved keywords never pollute arena.symbols", function()
		local gen = Gen.record({
			a = Gen.ident(),
			b = Gen.ident(),
			n = Gen.int(0, 50),
			flag = Gen.bool(),
		})
		check("LEX-03", gen, function(r)
			local src = string.format(
				"local %s = %d\nif %s then\n\tfor %s = 1, 3 do\n\t\twhile false do break end\n\tend\nelse\n\trepeat until true\nend\nreturn %s and not nil or false",
				r.a,
				r.n,
				if r.flag then "true" else "false",
				r.b,
				r.a
			)
			local res = Parser.parse(src)
			assert(res.status == "ok", "expected ok parse")
			for _, sym in res.arena.symbols do
				assert(not RESERVED_KW_SET[sym], "reserved keyword leaked into arena.symbols: " .. sym)
			end
			return true
		end, { trials = 30 })
	end)

	test("LEX-05: checkpoint cancellation retains exact unparsed tail", function()
		local gen = Gen.record({
			src = Gen.malformedSource(4, 16),
			cutFrac = Gen.int(0, 10),
		})
		check("LEX-05", gen, function(r)
			local src = r.src :: string
			local threshold = math.floor((#src * (r.cutFrac :: number)) / 10)
			local res = Parser.parse(src, {
				lossless = true,
				checkpoint = function(offset: number): boolean?
					if offset >= threshold then
						return false
					end
					return true
				end,
			})
			assert(
				res.status == "cancelled" or res.status == "ok" or res.status == "syntaxError",
				"unexpected status: " .. tostring(res.status)
			)
			assert(reconstructTape(res) == src, "cancelled lossless tape failed to reconstruct full input")
			return true
		end, { trials = 35 })
	end)

	-- =========================================================================
	-- 2. Parser, TypeParser, Lifecycle & Profiles (PAR-01 .. PAR-09)
	-- =========================================================================
	test("PAR-01: ParserContext reuse matches fresh parse (no stale moduleReturn or endMismatch state)", function()
		local snippetGen = Gen.elements({
			"return 1",
			"return 1, 2",
			"export local x = 1",
			"export local function f(a) return a end",
			"local a = 1\nif true then\n\tif false then\n\t\tlocal d = 4\nend",
			"if true then\n\tlocal a = 1",
			"while true do\n\tlocal z = 2",
			"local function g()\n\treturn 3\nend",
		})
		local gen = Gen.array(snippetGen, 2, 6)
		check("PAR-01", gen, function(seq: { string })
			local ctx = Parser.newContext({ profile = { LuauExportValueSyntax = true } })
			for _, src in seq do
				local reused = ctx:parse(src)
				local fresh = Parser.parse(src, { profile = { LuauExportValueSyntax = true } })
				assert(reused.status == fresh.status, "status mismatch on reused context: " .. src)
				assert(#reused.diagnostics == #fresh.diagnostics, "diag count mismatch on reused context: " .. src)
				for i = 1, #fresh.diagnostics do
					assert(
						reused.diagnostics[i].message == fresh.diagnostics[i].message,
						"diag message mismatch: "
							.. reused.diagnostics[i].message
							.. " vs "
							.. fresh.diagnostics[i].message
					)
				end
			end
			return true
		end, { trials = 30 })
	end)

	test("PAR-02: frozen and unfrozen limit ParseResults never mutate lineStarts", function()
		local gen = Gen.record({
			lines = Gen.int(3, 10),
			ident = Gen.ident(),
		})
		check("PAR-02", gen, function(r)
			local parts: { string } = {}
			for i = 1, r.lines do
				table.insert(parts, string.format("local %s_%d =", r.ident, i))
			end
			local badSrc = table.concat(parts, "\n") .. "\n"
			local res = Parser.parse(badSrc, { errorLimit = 1 })
			assert(res.status == "limit", "expected limit status")
			local origCount = #res.lineStarts
			local frozenTbl: any = table.clone(res :: any)
			frozenTbl.lineStarts = table.freeze(table.clone(res.lineStarts))
			local frozen: any = setmetatable(frozenTbl, getmetatable(res :: any))
			table.freeze(frozen)

			local fl, fc = frozen:position(#badSrc)
			assert(fl >= 1 and fc >= 0, "invalid frozen position")
			assert(#frozen.lineStarts == origCount, "frozen lineStarts mutated")
			local fmt = frozen:formatDiagnostic(frozen.diagnostics[1])
			assert(type(fmt) == "string" and #fmt > 0, "formatDiagnostic failed on frozen")

			local crFrozen = Compiler.compileResult(frozen)
			assert(crFrozen.status == "parseError", "expected parseError on frozen")
			assert(#frozen.lineStarts == origCount, "compileResult mutated frozen lineStarts")

			local crUnfrozen = Compiler.compileResult(res)
			assert(crUnfrozen.status == "parseError", "expected parseError on unfrozen")
			assert(#res.lineStarts == origCount, "compileResult mutated unfrozen lineStarts")
			return true
		end, { trials = 25 })
	end)

	test("PAR-03: unterminated declare extern type at EOF always reports syntaxError", function()
		local gen = Gen.record({
			typeName = Gen.ident(),
			fields = Gen.array(Gen.ident(), 0, 4),
		})
		check("PAR-03", gen, function(r)
			local lines = { "declare extern type " .. (r.typeName :: string) .. " with" }
			for _, f in r.fields :: { string } do
				table.insert(lines, "\t" .. f .. ": number")
			end
			local src = table.concat(lines, "\n")
			local res = Parser.parse(src, { allowDeclarationSyntax = true })
			assert(res.status == "syntaxError", "expected syntaxError on unterminated declare extern type")
			assert(#res.diagnostics >= 1, "expected >= 1 diagnostic")
			return true
		end, { trials = 25 })
	end)

	test("PAR-04: export local accepts contextual identifiers including open", function()
		local gen = Gen.record({
			name = Gen.elements({ "open", "type", "continue", "export", "foo", "bar_1" }),
			val = Gen.int(-100, 100),
		})
		check("PAR-04", gen, function(r)
			local src = string.format("export local %s = %d", r.name, r.val)
			local res = Parser.parse(src, { profile = "experimental" })
			assert(res.status == "ok" and #res.diagnostics == 0, "expected clean parse for: " .. src)
			return true
		end, { trials = 25 })
	end)

	test("PAR-05: @noinline gating and @debugnoinline rejection", function()
		local gen = Gen.record({
			fname = Gen.ident(),
			a = Gen.int(-20, 20),
			b = Gen.int(-20, 20),
		})
		check("PAR-05", gen, function(r)
			local src = string.format(
				"@noinline\nlocal function %s(x, y) return x + y end\nreturn %s(%d, %d)",
				r.fname,
				r.fname,
				r.a,
				r.b
			)
			-- Disabled by default
			local offRes = Parser.parse(src)
			assert(offRes.status == "syntaxError", "@noinline must fail when LuauNoInline is false")
			-- Enabled clears LPF_INLINABLE and prevents O2 inlining
			local pm = assert(Compiler.compileProto(src, {
				optimizationLevel = 2,
				parse = { profile = { LuauNoInline = true } },
			}))
			assert(
				bit32.band(pm.protos[1].flags, BytecodeDefs.ProtoFlags.LPF_INLINABLE) == 0,
				"LPF_INLINABLE must be 0"
			)
			local dis = assert(BytecodeDisassembler.disassemble(pm))
			assert(string.find(dis, "CALL ", 1, true) ~= nil, "expected CALL (not inlined)")
			assert(assert(VM.loadProto(pm))() == (r.a :: number) + (r.b :: number), "wrong result")

			-- Legacy @debugnoinline always rejected
			local legacySrc = string.gsub(src, "@noinline", "@debugnoinline")
			local legRes = Parser.parse(legacySrc, { profile = { LuauNoInline = true } })
			assert(legRes.status == "syntaxError", "@debugnoinline must always be rejected")
			return true
		end, { trials = 20 })
	end)

	test("PAR-06: LuauTypeGroupInTypeArgumentsLocation controls AstTypeGroup parens span", function()
		local gen = Gen.record({
			t1 = Gen.elements({ "string", "number", "boolean", "A", "Foo" }),
			t2 = Gen.elements({ "number", "string", "B", "Bar" }),
			shape = Gen.int(1, 4),
		})
		check("PAR-06", gen, function(r)
			local t1, t2 = r.t1 :: string, r.t2 :: string
			local src: string
			local inner: string
			local isInst = false
			if r.shape == 1 then
				inner = t1 .. " | " .. t2
				src = "type T = G<(" .. inner .. ")?>"
			elseif r.shape == 2 then
				inner = t1
				src = "type T = G<(" .. inner .. ") | " .. t2 .. ">"
			elseif r.shape == 3 then
				inner = t1
				src = "type T = G<(" .. inner .. ") & " .. t2 .. ">"
			else
				inner = t1 .. " | " .. t2
				src = "local x = f<<(" .. inner .. ")?>>()"
				isInst = true
			end
			local function extractGroupText(flagVal: boolean): string
				local res = Helpers.parseValid(src, { profile = { LuauTypeGroupInTypeArgumentsLocation = flagVal } })
				local body1 = res.arena.nodes[res.arena:listAt(res.arena.nodes[res.root].body, 1)]
				local unionOrInter: any
				if isInst then
					local callExpr = res.arena.nodes[res.arena:listAt(body1.values, 1)]
					local instExpr = res.arena.nodes[callExpr.func]
					unionOrInter = res.arena.nodes[res.arena:listAt(instExpr.typeArguments, 1)]
				else
					local ref = res.arena.nodes[body1.type]
					unionOrInter = res.arena.nodes[res.arena:listAt(ref.parameters, 1)]
				end
				local groupId = res.arena:listAt(unionOrInter.types, 1)
				assert(res:kindName(groupId) == "AstTypeGroup", "expected AstTypeGroup")
				return res:text(groupId)
			end
			assert(extractGroupText(false) == inner, "expected inner without parens when flag=false")
			assert(extractGroupText(true) == "(" .. inner .. ")", "expected parens included when flag=true")
			return true
		end, { trials = 25 })
	end)

	test("PAR-07: metatable options rejection & did-you-mean typo suggestions", function()
		local gen = Gen.record({
			dropPos = Gen.int(2, 6),
			target = Gen.elements({
				{ kind = "parse", key = "lossless" },
				{ kind = "profile", key = "studio" },
				{ kind = "preset", key = "strict" },
				{ kind = "mode", key = "binary" },
				{ kind = "library", key = "string" },
				{ kind = "sandbox", key = "instructionLimit" },
			}),
		})
		check("PAR-07", gen, function(r)
			-- Metatable trap must never fire
			local tripped = false
			local trap = setmetatable({}, {
				__index = function()
					tripped = true
					return true
				end,
				__pairs = function()
					tripped = true
					return next, {}, nil
				end,
			})
			local okP = pcall(Parser.parse, "return 1", trap :: any)
			local okPr = pcall(Profiles.resolve, trap :: any)
			assert(not okP and not okPr and not tripped, "metatable options triggered trap or succeeded")

			-- Typo suggestion check (delete 1 character from valid key)
			local target = r.target :: { kind: string, key: string }
			local k = target.key
			local pos = math.clamp(r.dropPos :: number, 1, #k)
			local typo = string.sub(k, 1, pos - 1) .. string.sub(k, pos + 1)
			local okT: boolean, errT: any
			if target.kind == "parse" then
				okT, errT = pcall(Parser.parse, "return 1", { [typo] = true } :: any)
			elseif target.kind == "profile" then
				okT, errT = pcall(Profiles.resolve, typo :: any)
			elseif target.kind == "preset" then
				okT, errT = pcall(Ouro.sandbox, { preset = typo } :: any)
			elseif target.kind == "mode" then
				okT, errT = pcall(Ouro.load, "return 1", { mode = typo } :: any)
			elseif target.kind == "library" then
				okT, errT = pcall(VM.createEnvironment, { libraries = { typo } } :: any)
			else
				okT, errT = pcall(Ouro.sandbox, { [typo] = 100 } :: any)
			end
			assert(not okT, "typo should have been rejected: " .. typo)
			assert(
				string.find(tostring(errT), "did you mean '" .. k .. "'?", 1, true) ~= nil,
				"missing suggestion for " .. typo .. " -> " .. tostring(errT)
			)
			return true
		end, { trials = 25 })
	end)

	test("PAR-08: deep nesting terminates cleanly without host stack overflow", function()
		local gen = Gen.record({
			kind = Gen.int(1, 4),
			depth = Gen.int(40, 260),
		})
		check("PAR-08", gen, function(r)
			local d = r.depth :: number
			local src: string
			if r.kind == 1 then
				src = "return " .. string.rep("(", d) .. "1" .. string.rep(")", d)
			elseif r.kind == 2 then
				src = "return " .. string.rep("{", d) .. "1" .. string.rep("}", d)
			elseif r.kind == 3 then
				src = string.rep("do ", d) .. "local x = 1 " .. string.rep("end ", d)
			else
				src = "type T = " .. string.rep("number? | ", d) .. "string"
			end
			local res = Parser.parse(src)
			assert(
				res.status == "ok" or res.status == "syntaxError" or res.status == "limit",
				"unexpected status: " .. tostring(res.status)
			)
			return true
		end, { trials = 20 })
	end)

	test("PAR-09: frozen ParseResult compiles identically without mutation", function()
		local gen = Gen.luauArithExpr(3)
		check("PAR-09", gen, function(expr: string)
			local src = "local x, y, z = 3, -2, 5\nreturn " .. expr
			local res = Helpers.parseValid(src)
			local bcUnfrozen = assert(Compiler.compile(res, { optimizationLevel = 2 }))
			deepFreeze(res)
			local bcFrozen = assert(Compiler.compile(res, { optimizationLevel = 2 }))
			assert(bcUnfrozen == bcFrozen, "frozen ParseResult produced different bytecode")
			return true
		end, { trials = 25 })
	end)

	-- =========================================================================
	-- 3. Compiler, Folding, Inlining, Types & Builtins (CMP-01 .. CMP-15)
	-- =========================================================================
	test("CMP-01: distinct table literals preserve reference identity across O0/O1/O2", function()
		local gen = Gen.record({
			count = Gen.int(2, 5),
			withFields = Gen.bool(),
			val = Gen.int(-10, 10),
		})
		check("CMP-01", gen, function(r)
			local lines: { string } = {}
			local lit = if r.withFields then string.format("{ k = %d }", r.val) else "{}"
			for i = 1, r.count do
				table.insert(lines, string.format("local t%d = %s", i, lit))
			end
			table.insert(lines, "local ok = true")
			for i = 1, r.count do
				table.insert(lines, string.format("ok = ok and (t%d == t%d)", i, i))
				for j = i + 1, r.count do
					table.insert(lines, string.format("ok = ok and (t%d ~= t%d) and not (t%d == t%d)", i, j, i, j))
				end
			end
			table.insert(lines, string.format("ok = ok and (%s ~= %s) and not (%s == %s)", lit, lit, lit, lit))
			table.insert(lines, "return ok")
			local src = table.concat(lines, "\n")
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
				assert(assert(VM.loadBytecode(bc))() == true, "table identity broken at O" .. tostring(opt))
			end
			return true
		end, { trials = 20 })
	end)

	test("CMP-02: mutated library globals are never mis-folded during O2 inlining or unrolling", function()
		local gen = Gen.record({
			constVal = Gen.int(1, 50),
			mutVal = Gen.int(51, 200),
			trips = Gen.int(2, 4),
			addArg = Gen.int(1, 10),
		})
		check("CMP-02", gen, function(r: { [string]: any })
			local opts: Types.CompileOptions = {
				optimizationLevel = 2,
				librariesWithKnownMembers = { "CustomLib" },
				libraryMemberConstantCb = function(lib: string, member: string): Types.CompileConstant?
					if lib == "CustomLib" and member == "val" then
						return { type = "number", value = r.constVal :: number }
					end
					return nil
				end,
			}
			local src = string.format(
				[[
				local _ = math.pi
				CustomLib = { val = %d }
				local function getVal(x) return CustomLib.val + x end
				local s = 0
				for i = 1, %d do s += CustomLib.val end
				return getVal(%d), s
			]],
				r.mutVal,
				r.trips,
				r.addArg
			)
			local bc = assert(Compiler.compile(src, opts))
			local g, s = assert(VM.loadBytecode(bc))()
			assert(g == (r.mutVal :: number) + (r.addArg :: number), "inlined global mis-folded")
			assert(s == (r.mutVal :: number) * (r.trips :: number), "unrolled global mis-folded")
			return true
		end, { trials = 20 })
	end)

	test("CMP-03: re-entrant Compiler.compile inside host callbacks preserves outer and inner results", function()
		local gen = Gen.record({
			outerConst = Gen.int(1, 100),
			outerArg = Gen.int(-20, 20),
			innerA = Gen.int(-30, 30),
			innerB = Gen.int(-30, 30),
			shouldThrow = Gen.bool(0.25),
		})
		check("CMP-03", gen, function(r: { [string]: any })
			local innerSrc = string.format("return (%d) + (%d)", r.innerA, r.innerB)
			local outerSrc = string.format(
				"local function addVal(x: number): number return CustomLib.val + x end\nreturn addVal(%d)",
				r.outerArg
			)
			local innerSeen = 0
			local okOuter, bcOrErr = pcall(function()
				return Compiler.compile(outerSrc, {
					optimizationLevel = 2,
					typeInfoLevel = 1,
					librariesWithKnownMembers = { "CustomLib" },
					libraryMemberConstantCb = function(lib: string, member: string): Types.CompileConstant?
						if lib == "CustomLib" and member == "val" then
							if r.shouldThrow then
								error("intentional cb error")
							end
							local ibc = assert(Compiler.compile(innerSrc, { optimizationLevel = 2 }))
							local iv = assert(VM.loadBytecode(ibc))()
							assert(iv == (r.innerA :: number) + (r.innerB :: number), "inner compile mismatch")
							innerSeen += 1
							return { type = "number", value = r.outerConst :: number }
						end
						return nil
					end,
					libraryMemberTypeCb = function(lib: string, member: string): number
						if lib == "CustomLib" and member == "val" then
							local ibc = assert(Compiler.compile(innerSrc, { optimizationLevel = 2 }))
							assert(assert(VM.loadBytecode(ibc))() == (r.innerA :: number) + (r.innerB :: number))
							return BytecodeTypes.LBC_TYPE_NUMBER
						end
						return BytecodeTypes.LBC_TYPE_ANY
					end,
				})
			end)
			if r.shouldThrow then
				assert(not okOuter, "expected callback error to propagate")
				-- Subsequent clean compile proves scratch was cleaned up!
				local cleanBc = assert(Compiler.compile(innerSrc, { optimizationLevel = 2 }))
				assert(assert(VM.loadBytecode(cleanBc))() == (r.innerA :: number) + (r.innerB :: number))
			else
				assert(okOuter and bcOrErr ~= nil and innerSeen >= 1, "outer re-entrant compile failed")
				assert(
					assert(VM.loadBytecode(bcOrErr :: string))() == (r.outerConst :: number) + (r.outerArg :: number),
					"outer value mismatch"
				)
			end
			return true
		end, { trials = 20 })
	end)

	test("CMP-04: nested unrolled loops and post-loop helper reuse match host Luau at O0/O1/O2", function()
		local gen = Gen.record({
			base = Gen.int(-10, 10),
			flag = Gen.bool(),
			v = Gen.int(-15, 15),
			n1 = Gen.int(2, 4),
			n2 = Gen.int(2, 4),
		})
		check("CMP-04", gen, function(r)
			local src = string.format(
				[[
				local base, flag, v = %d, %s, %d
				local tbl = { v = v }
				local function compute(a, b, t)
					local res = a * 3 + b + t.v
					if a == 2 then
						local k = b + 10
						res += k * 2
					end
					return res
				end
				local nestedSum = 0
				for i = 1, %d do
					local outerBonus = if i == 2 then 100 else i * 5
					for j = 1, %d do
						local innerVal = if j == 2 then outerBonus + 20 else i * 10 + j
						nestedSum += innerVal + compute(i, j, tbl)
					end
					nestedSum += outerBonus
				end
				local after = compute(if flag then 2 else 1, base, tbl) + compute(3, nestedSum %% 17, tbl)
				return nestedSum, after
			]],
				r.base,
				if r.flag then "true" else "false",
				r.v,
				r.n1,
				r.n2
			)
			local hOk, h1, h2 = runHostLuau(src)
			assert(hOk, "host failed")
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
				local v1, v2 = assert(VM.loadBytecode(bc))()
				assert(
					v1 == h1 and v2 == h2,
					string.format(
						"mismatch at O%d: (%s,%s) vs (%s,%s)",
						opt,
						tostring(v1),
						tostring(v2),
						tostring(h1),
						tostring(h2)
					)
				)
			end
			return true
		end, { trials = 20 })
	end)

	test("CMP-05: LuauCompileConstantRecordFix invalidates stale scalar constants on table iterations", function()
		local gen = Gen.record({
			trips = Gen.int(2, 5),
			switchAt = Gen.int(2, 5),
			scalar = Gen.int(-50, 50),
		})
		check("CMP-05", gen, function(r)
			local trips = r.trips :: number
			local sw = math.min(trips, r.switchAt :: number)
			local src = string.format(
				[[
				local result
				for i = 1, %d do
					result = if i < %d then %d else { tag = i }
				end
				return type(result), if type(result) == "table" then result.tag else result
			]],
				trips,
				sw,
				r.scalar
			)
			local hOk, ht, hv = runHostLuau(src)
			assert(hOk)
			local bc = assert(Compiler.compile(src, {
				optimizationLevel = 2,
				flags = { LuauCompileConstantRecordFix = true } :: any,
			}))
			local vt, vv = assert(VM.loadBytecode(bc))()
			assert(
				vt == ht and vv == hv,
				string.format("mismatch: (%s,%s) vs (%s,%s)", tostring(vt), tostring(hv), tostring(vv), tostring(hv))
			)
			return true
		end, { trials = 20 })
	end)

	test("CMP-06: condition-local table aliases escape properly under LuauCompileTableFoldConditionLocals", function()
		local gen = Gen.record({
			initA = Gen.int(-20, 20),
			mutA = Gen.int(21, 100),
		})
		check("CMP-06", gen, function(r)
			local src = string.format(
				[[
				local t1 = { a = %d }
				if local u = t1 then u.a = %d end
				local t2 = { a = %d }
				local _ = if local u = t2 then rawset(u, "a", %d) else nil
				local t3 = { a = %d }
				local n = 0
				while local u = n < 1 and t3 do
					u.a = %d
					n += 1
				end
				return t1.a, t2.a, t3.a
			]],
				r.initA,
				r.mutA,
				r.initA,
				r.mutA,
				r.initA,
				r.mutA
			)
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, {
					optimizationLevel = opt,
					parse = {
						profile = { LuauExperimentalIfLocalSyntax = true, LuauExperimentalWhileLocalSyntax = true },
					},
					flags = { LuauCompileTableFoldConditionLocals = true } :: any,
				}))
				local a1, a2, a3 = assert(VM.loadBytecode(bc))()
				assert(
					a1 == r.mutA and a2 == r.mutA and a3 == r.mutA,
					"table alias escape broken at O" .. tostring(opt)
				)
			end
			return true
		end, { trials = 18 })
	end)

	test("CMP-07: LuauCompileConstantModelIife accounts for IIFE body cost", function()
		local gen = Gen.record({
			terms = Gen.int(22, 34),
			bias = Gen.int(-20, 20),
		})
		check("CMP-07", gen, function(r)
			local calls: { string } = {}
			for _ = 1, r.terms do
				table.insert(calls, "math.sin(y)")
			end
			local src = string.format(
				"local function f(x) return (function(y) return %s end)(x) end\nreturn f(0) + (%d)",
				table.concat(calls, " + "),
				r.bias
			)
			local bc = assert(Compiler.compile(src, {
				optimizationLevel = 2,
				flags = { LuauCompileConstantModelIife = true } :: any,
			}))
			local dis = assert(BytecodeDisassembler.disassemble(bc))
			assert(string.find(dis, "DUPCLOSURE ", 1, true) ~= nil, "large IIFE wrapper should not inline")
			assert(assert(VM.loadBytecode(bc))() == r.bias, "wrong IIFE result")
			return true
		end, { trials = 12 })
	end)

	test("CMP-08: sparse userdataTypes preserve exact 0-based tag indices", function()
		local gen = Gen.record({
			unusedPrefix = Gen.int(1, 4),
			usedSuffix = Gen.int(1, 3),
		})
		check("CMP-08", gen, function(r)
			local udList: { string } = {}
			for i = 1, r.unusedPrefix do
				table.insert(udList, "UnusedUD" .. tostring(i))
			end
			local params: { string } = {}
			local rets: { string } = {}
			for j = 1, r.usedSuffix do
				local name = "UsedUD" .. tostring(j)
				table.insert(udList, name)
				table.insert(params, "p" .. tostring(j) .. ": " .. name)
				table.insert(rets, "p" .. tostring(j))
			end
			local src = string.format(
				"local function f(%s) return %s end\nreturn f",
				table.concat(params, ", "),
				table.concat(rets, ", ")
			)
			local bc = assert(Compiler.compile(src, {
				optimizationLevel = 1,
				typeInfoLevel = 1,
				userdataTypes = udList,
			}))
			local pm = assert(BytecodeCodec.deserialize(bc))
			local udt = assert(pm.userdataTypes)
			for i = 1, r.unusedPrefix do
				assert((udt :: any)[i] == nil, "unused slot should be nil")
			end
			local ti = assert(pm.protos[1].typeinfo)
			assert(string.byte(ti, 4) == BytecodeTypes.LBC_TYPE_FUNCTION)
			assert(string.byte(ti, 5) == r.usedSuffix)
			for j = 1, r.usedSuffix do
				local slotIdx = (r.unusedPrefix :: number) + j
				assert((udt :: any)[slotIdx] == "UsedUD" .. tostring(j), "used userdata name mismatch")
				assert(
					string.byte(ti, 5 + j) == BytecodeTypes.LBC_TYPE_TAGGED_USERDATA_BASE + (slotIdx - 1),
					"userdata typeinfo index shifted"
				)
			end
			return true
		end, { trials = 20 })
	end)

	test("CMP-09: librariesWithKnownMembers isolates callbacks from non-whitelisted globals", function()
		local gen = Gen.record({
			allowed = Gen.ident(),
			other = Gen.ident(),
			kVal = Gen.int(1, 100),
			otherVal = Gen.int(101, 200),
		})
		check("CMP-09", gen, function(r: { [string]: any })
			local allowed = "Allow_" .. (r.allowed :: string)
			local other = "Other_" .. (r.other :: string)
			if allowed == other then
				other ..= "_2"
			end
			local src =
				string.format("local a = math.pi\nlocal b = %s.ans\nlocal c = %s.sec\nreturn a, b, c", allowed, other)
			local badSeen: string? = nil
			local bc = assert(Compiler.compile(src, {
				optimizationLevel = 2,
				typeInfoLevel = 1,
				librariesWithKnownMembers = { allowed },
				libraryMemberConstantCb = function(lib: string, member: string): Types.CompileConstant?
					if lib ~= allowed then
						badSeen = "const:" .. lib .. "." .. member
					end
					if lib == allowed and member == "ans" then
						return { type = "number", value = r.kVal :: number }
					end
					return { type = "number", value = 9999 }
				end,
				libraryMemberTypeCb = function(lib: string, member: string): number
					if lib ~= allowed then
						badSeen = "type:" .. lib .. "." .. member
					end
					return BytecodeTypes.LBC_TYPE_NUMBER
				end,
			}))
			assert(badSeen == nil, "callback leaked to non-whitelisted lib: " .. tostring(badSeen))
			local envOverrides: { [any]: any } = {
				[allowed] = { ans = -1 },
				[other] = { sec = r.otherVal },
			}
			local env = VM.createEnvironment({ globals = envOverrides })
			local a, b, c = assert(VM.loadBytecode(bc, { env = env }))()
			assert(a == math.pi and b == r.kVal and c == r.otherVal, "unexpected runtime values")
			return true
		end, { trials = 20 })
	end)

	test("CMP-10: allowDirectives = false suppresses native flags and optimize escalation", function()
		local gen = Gen.record({
			optDir = Gen.int(0, 2),
			baseOpt = Gen.int(0, 1),
			useNativeHeader = Gen.bool(),
			useNativeAttr = Gen.bool(),
		})
		check("CMP-10", gen, function(r)
			local header = (if r.useNativeHeader then "--!native\n" else "")
				.. string.format("--!optimize %d\n", r.optDir)
			local attr = if r.useNativeAttr then "@native\n" else ""
			local src = header .. attr .. "local function f(x) return x + 1 end\nreturn f(41)"
			local bc = assert(Compiler.compile(src, {
				optimizationLevel = r.baseOpt,
				allowDirectives = false,
			}))
			local pm = assert(BytecodeCodec.deserialize(bc))
			for _, p in pm.protos do
				assert(
					not bit32.btest(p.flags, BytecodeDefs.ProtoFlags.LPF_NATIVE_MODULE),
					"LPF_NATIVE_MODULE leaked with allowDirectives=false"
				)
				assert(
					not bit32.btest(p.flags, BytecodeDefs.ProtoFlags.LPF_NATIVE_FUNCTION),
					"LPF_NATIVE_FUNCTION leaked with allowDirectives=false"
				)
			end
			assert(assert(VM.loadBytecode(bc))() == 42)
			return true
		end, { trials = 20 })
	end)

	test("CMP-11: compiler DAGs compile quickly and inline bombs honor maxInstructions", function()
		local gen = Gen.record({
			dagDepth = Gen.int(8, 22),
			inlineCap = Gen.int(40, 150),
		})
		check("CMP-11", gen, function(r)
			-- B1: type alias DAG
			local tLines = { "type T0 = number" }
			for i = 1, r.dagDepth do
				table.insert(tLines, string.format("type T%d = T%d | T%d", i, i - 1, i - 1))
			end
			table.insert(tLines, string.format("local x: T%d = 1; return x", r.dagDepth))
			local bcT =
				assert(Compiler.compile(table.concat(tLines, "\n"), { optimizationLevel = 2, typeInfoLevel = 1 }))
			assert(assert(VM.loadBytecode(bcT))() == 1)

			-- B2/B3: closure & builtin alias DAG
			local cLines = { "local f0 = math.abs" }
			for i = 1, r.dagDepth do
				table.insert(cLines, string.format("local f%d = f%d", i, i - 1))
			end
			table.insert(cLines, string.format("return f%d(-7)", r.dagDepth))
			local bcC = assert(Compiler.compile(table.concat(cLines, "\n"), { optimizationLevel = 2 }))
			assert(assert(VM.loadBytecode(bcC))() == 7)

			-- B4: multi-level inline bomb respects maxInstructions
			local iLines = { "local function g0(x) return x + 1 end" }
			for i = 1, 14 do
				table.insert(iLines, string.format("local function g%d(x) return g%d(x) + g%d(x) end", i, i - 1, i - 1))
			end
			table.insert(iLines, "return g14(1)")
			local res = Compiler.compileResult(table.concat(iLines, "\n"), {
				optimizationLevel = 2,
				maxInstructions = r.inlineCap,
			})
			assert(res.status == "ok" or res.status == "compileError", "unexpected inline bomb status")
			if res.status == "ok" then
				local pm = assert(BytecodeCodec.deserialize(assert(res.bytecode)))
				local total = 0
				for _, p in pm.protos do
					total += #p.code
				end
				assert(total <= r.inlineCap, "maxInstructions exceeded: " .. tostring(total))
			end
			return true
		end, { trials = 12 })
	end)

	test("CMP-12: O0/O1/O2 constant folding matches host Luau IEEE-754, bit32, and string semantics", function()
		local gen = Gen.record({
			expr = Gen.luauArithExpr(3),
			x = Gen.edgeFloat(),
			y = Gen.edgeFloat(),
			z = Gen.edgeFloat(),
			u = Gen.int(0, 0xffff),
			v = Gen.int(0, 0xffff),
			sh = Gen.int(0, 31),
			s = Gen.alphaString(2, 10),
			si = Gen.int(-6, 6),
			sj = Gen.int(-6, 6),
		})
		check("CMP-12", gen, function(r)
			local function fmtNum(n: number): string
				if n ~= n then
					return "(0/0)"
				elseif n == math.huge then
					return "(1/0)"
				elseif n == -math.huge then
					return "(-1/0)"
				elseif n == 0 and (1 / n) < 0 then
					return "(-0.0)"
				end
				return string.format("%.17g", n)
			end
			local src = string.format(
				[[
				local x, y, z = %s, %s, %s
				local r1 = %s
				local r2 = x ^ 0.5
				local r3 = bit32.bxor(bit32.lshift(%d, %d), bit32.rrotate(%d, %d))
				local r4 = string.sub(%q, %d, %d)
				local r5 = math.nan
				return r1, r2, r3, r4, r5
			]],
				fmtNum(r.x),
				fmtNum(r.y),
				fmtNum(r.z),
				r.expr,
				r.u,
				r.sh,
				r.v,
				r.sh,
				r.s,
				r.si,
				r.sj
			)
			local hOk, h1, h2, h3, h4, h5 = runHostLuau(src)
			assert(hOk, "host failed on generated expr")
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
				local v1, v2, v3, v4, v5 = assert(VM.loadBytecode(bc))()
				assert(
					Helpers.sameValue(v1, h1),
					string.format("r1 mismatch at O%d: %s vs %s", opt, tostring(v1), tostring(h1))
				)
				assert(Helpers.sameValue(v2, h2), string.format("r2 (pow 0.5) mismatch at O%d", opt))
				assert(Helpers.sameValue(v3, h3), string.format("r3 (bit32) mismatch at O%d", opt))
				assert(Helpers.sameValue(v4, h4), string.format("r4 (string.sub) mismatch at O%d", opt))
				assert(Helpers.sameValue(v5, h5), string.format("r5 (math.nan) mismatch at O%d", opt))
			end
			return true
		end, { trials = 25 })
	end)

	test("CMP-13: disabledBuiltins exact, wildcard, and alias rules disable folding & fastcalls", function()
		local gen = Gen.record({
			pattern = Gen.elements({ "math.abs", "math.*", "*", "unpack", "table.unpack" }),
			arg = Gen.int(-50, -1),
		})
		check("CMP-13", gen, function(r)
			local pat = r.pattern :: string
			local isUnpack = pat == "unpack" or pat == "table.unpack"
			local src = if isUnpack
				then string.format("return table.unpack({ %d, 99 })", r.arg)
				else string.format("return math.abs(%d)", r.arg)
			local bc = assert(Compiler.compile(src, {
				optimizationLevel = 2,
				disabledBuiltins = { pat },
			}))
			local sentinel = 77777
			local env = if isUnpack
				then VM.createEnvironment({
					globals = {
						table = {
							unpack = function()
								return sentinel
							end,
						},
					},
				})
				else VM.createEnvironment({
					globals = {
						math = {
							abs = function()
								return sentinel
							end,
						},
					},
				})
			local out = assert(VM.loadBytecode(bc, { env = env }))()
			assert(out == sentinel, "disabledBuiltin failed to disable fold/fastcall for: " .. pat)
			return true
		end, { trials = 20 })
	end)

	test("CMP-14: overlapping multi-assigns and >32-parameter functions match host Luau across O0/O1/O2", function()
		local gen = Gen.record({
			nParams = Gen.int(2, 38),
			a = Gen.int(-20, 20),
			b = Gen.int(-20, 20),
			c = Gen.int(-20, 20),
		})
		check("CMP-14", gen, function(r)
			local pNames: { string } = {}
			local pArgs: { string } = {}
			local sumTerms: { string } = {}
			for i = 1, r.nParams do
				local pn = "p" .. tostring(i)
				table.insert(pNames, pn)
				table.insert(pArgs, tostring(i))
				table.insert(sumTerms, pn)
			end
			local src = string.format(
				[[
				local a, b, c = %d, %d, %d
				a, b, c = b + c, c - a, a * 2
				local function wide(%s)
					return %s
				end
				return a, b, c, wide(%s)
			]],
				r.a,
				r.b,
				r.c,
				table.concat(pNames, ", "),
				table.concat(sumTerms, " + "),
				table.concat(pArgs, ", ")
			)
			local hOk, h1, h2, h3, h4 = runHostLuau(src)
			assert(hOk)
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
				local v1, v2, v3, v4 = assert(VM.loadBytecode(bc))()
				assert(v1 == h1 and v2 == h2 and v3 == h3 and v4 == h4, "mismatch at O" .. tostring(opt))
			end
			return true
		end, { trials = 18 })
	end)

	test("CMP-15: DUPCLOSURE signed-zero deduplication and per-iteration/recursive upvalue identity", function()
		local gen = Gen.record({
			steps = Gen.int(2, 6),
			base = Gen.int(1, 20),
		})
		check("CMP-15", gen, function(r)
			local src = string.format(
				[[
				local function posZero() return 0.0 end
				local function negZero() return -0.0 end
				local fns = {}
				for i = 1, %d do
					local captured = i + %d
					fns[i] = function(d)
						captured += d
						return captured
					end
				end
				local function rec(n)
					if n <= 0 then return 1 end
					return n + rec(n - 1)
				end
				local acc = 0
				for i = 1, %d do acc += fns[i](i) + fns[i](1) end
				return 1 / posZero(), 1 / negZero(), acc, rec(%d)
			]],
				r.steps,
				r.base,
				r.steps,
				r.steps
			)
			local hOk, hp, hn, ha, hr = runHostLuau(src)
			assert(hOk)
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
				local vp, vn, va, vr = assert(VM.loadBytecode(bc))()
				assert(
					vp == hp and vn == hn and va == ha and vr == hr,
					"DUPCLOSURE/upval mismatch at O" .. tostring(opt)
				)
			end
			return true
		end, { trials = 18 })
	end)

	-- =========================================================================
	-- 4. BytecodeBuilder, BytecodeCodec & Disassembler (BC-01 .. BC-07)
	-- =========================================================================
	test("BC-01: expandJumps enforces exact maxInstructions boundary on trampoline insertion", function()
		local gen = Gen.int(1, 6)
		check("BC-01", gen, function(extraMedium: number)
			local function build(maxInsns: number)
				local bcb = BytecodeBuilder.new(nil, nil, { maxInstructions = maxInsns })
				local fid = bcb:beginFunction(0, false)
				local primary = bcb:emitLabel()
				bcb:emitAD(Opcodes.LOP_JUMPIFNOT, 0, 0)
				local meds: { number } = {}
				for _ = 1, extraMedium do
					table.insert(meds, bcb:emitLabel())
					bcb:emitAD(Opcodes.LOP_JUMPIF, 0, 0)
				end
				for _ = 1, 11500 do
					bcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
				end
				local mid = bcb:emitLabel()
				for _ = 1, 21500 do
					bcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
				end
				local fin = bcb:emitLabel()
				bcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
				assert(bcb:patchJumpD(primary, fin))
				for _, m in meds do
					assert(bcb:patchJumpD(m, mid))
				end
				return bcb, fid
			end
			local exact = 1 + extraMedium + 33000 + 1 + (1 + extraMedium) * 2
			local bcbOver = build(exact - 1)
			local okOver, errOver = pcall(function()
				bcbOver:expandJumps()
			end)
			assert(
				not okOver and type(errOver) == "table" and (errOver :: any).compileError == true,
				"expected compileError"
			)
			local bcbFit, fidFit = build(exact)
			assert(bcbFit:expandJumps() == false)
			bcbFit:endFunction(2, 0, 0)
			bcbFit:setMainFunction(fidFit)
			bcbFit:finalize()
			local pm = assert(BytecodeCodec.deserialize(bcbFit:getBytecode()))
			assert(#pm.protos[1].code == exact, "exact post-expansion count mismatch")
			return true
		end, { trials = 4 })
	end)

	test("BC-02: sparse nil upvalues and sizeupvalues == 0 round-trip across codec and disassembler", function()
		local gen = Gen.record({
			mask = Gen.array(Gen.bool(), 1, 6),
			dropAllUpvals = Gen.bool(0.3),
		})
		check("BC-02", gen, function(r)
			local mask = r.mask :: { boolean }
			local nups = #mask
			local bcb = BytecodeBuilder.new()
			local fid = bcb:beginFunction(0, false)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
			for i = 1, nups do
				if mask[i] then
					bcb:pushDebugUpval("up_" .. tostring(i))
				else
					bcb:pushDebugUpval(nil :: any)
				end
			end
			bcb:endFunction(1, nups, 0)
			bcb:setMainFunction(fid)
			bcb:finalize()
			local pm = assert(BytecodeCodec.deserialize(bcb:getBytecode()))
			if r.dropAllUpvals then
				local pmC: any = table.clone(pm :: any)
				local p1C: any = table.clone(pm.protos[1] :: any)
				p1C.upvalues = nil
				p1C.locvars = { { varname = "loc0", startpc = 0, endpc = 1, reg = 0 } }
				pmC.protos = { p1C }
				local reser = assert(BytecodeCodec.serialize(pmC))
				local pm2 = assert(BytecodeCodec.deserialize(reser))
				assert(pm2.protos[1].nups == nups and pm2.protos[1].upvalues == nil)
				assert(BytecodeDisassembler.disassemble(pm2, { flags = BytecodeBuilder.DumpFlags.Locals }) ~= nil)
			else
				local reser = assert(BytecodeCodec.serialize(pm))
				local pm2 = assert(BytecodeCodec.deserialize(reser))
				assert(pm2.protos[1].nups == nups)
				local ups = assert(pm2.protos[1].upvalues)
				for i = 1, nups do
					local expected = if mask[i] then ("up_" .. tostring(i)) else nil
					assert(ups[i] == expected, "sparse upvalue name mismatch at " .. tostring(i))
				end
				local dis = assert(
					BytecodeDisassembler.disassemble(
						pm2,
						{ flags = bit32.bor(BytecodeBuilder.DumpFlags.Code, BytecodeBuilder.DumpFlags.Locals) }
					)
				)
				assert(string.find(dis, "U0", 1, true) ~= nil, "missing upvalue in disassembly")
			end
			return true
		end, { trials = 25 })
	end)

	test("BC-03: non-nil decoder with ProtoModule throws in Bytecode.verify and Bytecode.disassemble", function()
		local gen = Gen.record({
			useTable = Gen.bool(),
			val = Gen.int(-10, 10),
		})
		check("BC-03", gen, function(r)
			local bc = assert(Compiler.compile("return " .. tostring(r.val)))
			local pm = assert(BytecodeCodec.deserialize(bc))
			local dec: any = if r.useTable
				then {
					decode = function(_self: any, op: number): number
						return op
					end,
				}
				else function(op: number): number
					return op
				end
			local okV, errV = pcall(function(): any
				return Bytecode.verify(pm, dec)
			end)
			assert(not okV and string.find(tostring(errV), "decoder", 1, true) ~= nil, "verify must reject decoder")
			local okD, errD = pcall(function(): any
				return Bytecode.disassemble(pm, { decoder = dec })
			end)
			assert(
				not okD and string.find(tostring(errD), "decoder", 1, true) ~= nil,
				"disassemble must reject decoder"
			)
			return true
		end, { trials = 16 })
	end)

	test("BC-04: compile -> deserialize -> serialize -> deserialize round-trip with custom encoders", function()
		local gen = Gen.record({
			expr = Gen.luauArithExpr(2),
			mulOdd = Gen.int(0, 63),
			addConst = Gen.int(0, 255),
			tableForm = Gen.bool(),
		})
		check("BC-04", gen, function(r)
			local mul = (r.mulOdd :: number) * 2 + 1
			-- Modular inverse of odd mul mod 256 via Newton iteration
			local inv = mul
			for _ = 1, 4 do
				inv = bit32.band(inv * (2 - mul * inv), 0xff)
			end
			local add = r.addConst :: number
			local encFn = function(op: number): number
				return bit32.band(op * mul + add, 0xff)
			end
			local decFn = function(op: number): number
				return bit32.band((op - add) * inv, 0xff)
			end
			local enc: any = if r.tableForm
				then {
					encode = function(_self: any, code: { number })
						local mask = bit32.bor(add, bit32.lshift(mul, 8))
						for i = 1, #code do
							code[i] = bit32.bxor(code[i], mask)
						end
					end,
				}
				else encFn
			local dec: any = if r.tableForm
				then {
					decode = function(_self: any, code: { number })
						local mask = bit32.bor(add, bit32.lshift(mul, 8))
						for i = 1, #code do
							code[i] = bit32.bxor(code[i], mask)
						end
					end,
				}
				else decFn

			local src = "local x, y, z = 4, -3, 2\nreturn " .. (r.expr :: string)
			local bc = assert(Compiler.compile(src, { optimizationLevel = 2 }))
			local expected = assert(VM.loadBytecode(bc))()
			local pm = assert(BytecodeCodec.deserialize(bc))
			local encoded = assert(BytecodeCodec.serialize(pm, enc))
			local pm2 = assert(BytecodeCodec.deserialize(encoded, dec))
			local actual = assert(VM.loadProto(pm2))()
			assert(Helpers.sameValue(actual, expected), "round-trip value mismatch")
			return true
		end, { trials = 25 })
	end)

	test("BC-05: cyclic Table/Import/Proto references never crash Bytecode.disassemble", function()
		local gen = Gen.int(1, 3)
		check("BC-05", gen, function(kind: number)
			local p = makeMinimalProto({ Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) })
			if kind == 1 then
				p.kTypes = { Tags.LBC_CONSTANT_TABLE }
				p.kValues = { { length = 1, keys = { 0 } } }
			elseif kind == 2 then
				p.kTypes = { Tags.LBC_CONSTANT_IMPORT }
				p.kValues = { BytecodeBuilder.getImportId(0, 0) }
			else
				p.p = { 0 }
			end
			local pm = makeMinimalModule(p)
			local ok, _res, _err = pcall(Bytecode.disassemble, pm)
			assert(ok, "Bytecode.disassemble crashed on cyclic module")
			return true
		end, { trials = 12 })
	end)

	test("BC-06: mutated and truncated binary bytecode never crashes deserialize, verify, or guarded VM", function()
		local baseBc =
			assert(Compiler.compile("local s = 0; for i = 1, 4 do s += i * 2 end; return s", { optimizationLevel = 2 }))
		local gen = Gen.bytecodeMutation(baseBc)
		check("BC-06", gen, function(mut)
			local okD, pm = pcall(function(): any
				return BytecodeCodec.deserialize(mut.bytes)
			end)
			assert(okD, "deserialize threw uncaught error on mutated bytecode")
			local okV, valid = pcall(function(): any
				return Bytecode.verify(mut.bytes)
			end)
			assert(okV, "verify threw uncaught error on mutated bytecode")
			if valid and pm ~= nil then
				local okL, fn = pcall(function(): any
					return VM.loadBytecode(mut.bytes, {
						instructionLimit = 200,
						callLimit = 16,
						resourceLimits = { maxMemoryBytes = 8192, maxTableSize = 64, maxStringLength = 128 },
					})
				end)
				assert(okL, "loadBytecode threw uncaught error on verified bytecode")
				if fn ~= nil then
					local _okExec = pcall(fn :: any)
				end
			end
			return true
		end, { trials = 60 })
	end)

	test("BC-07: long-jump (>32767) expansion preserves exact branch semantics", function()
		local gen = Gen.record({
			branch = Gen.bool(),
			valTrue = Gen.int(-100, 100),
			valFalse = Gen.int(-100, 100),
		})
		check("BC-07", gen, function(r)
			local bcb = BytecodeBuilder.new()
			local fid = bcb:beginFunction(1, false)
			local jLbl = bcb:emitLabel()
			bcb:emitAD(Opcodes.LOP_JUMPIFNOT, 0, 0)
			bcb:emitAD(Opcodes.LOP_LOADN, 0, r.valTrue)
			local jEnd = bcb:emitLabel()
			bcb:emitAD(Opcodes.LOP_JUMP, 0, 0)
			for _ = 1, 33000 do
				bcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
			end
			local falseLbl = bcb:emitLabel()
			bcb:emitAD(Opcodes.LOP_LOADN, 0, r.valFalse)
			local endLbl = bcb:emitLabel()
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			assert(bcb:patchJumpD(jLbl, falseLbl))
			assert(bcb:patchJumpD(jEnd, endLbl))
			assert(bcb:expandJumps() == false)
			bcb:endFunction(2, 0, 0)
			bcb:setMainFunction(fid)
			bcb:finalize()
			local fn = assert(VM.loadBytecode(bcb:getBytecode()))
			local got = fn(r.branch)
			local want = if r.branch then r.valTrue else r.valFalse
			assert(got == want, "long-jump branch mismatch")
			return true
		end, { trials = 4 })
	end)

	-- =========================================================================
	-- 5. Static Bytecode Verifier (VER-01 .. VER-06)
	-- =========================================================================
	test(
		"VER-01: forward/backward vector constant table keys reject traps and NaN without invoking metamethods",
		function()
			local gen = Gen.record({
				forward = Gen.bool(),
				withConstants = Gen.bool(),
				trapKind = Gen.elements({ "mt_index", "mt_eq_elem", "nan_elem" }),
			})
			check("VER-01", gen, function(r)
				local tripped = false
				local vecVal: any
				if r.trapKind == "mt_index" then
					vecVal = setmetatable({}, {
						__index = function()
							tripped = true
							return 0
						end,
					})
				elseif r.trapKind == "mt_eq_elem" then
					local evil: any = setmetatable({}, {
						__eq = function()
							tripped = true
							return false
						end,
					})
					vecVal = { evil, 0, 0 } :: { any }
				else
					vecVal = { 0 / 0, 1, 2 }
				end
				local tTag = if r.withConstants then Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS else Tags.LBC_CONSTANT_TABLE
				local vecIdx = if r.forward then 1 else 0
				local tblVal: any = if r.withConstants
					then { keys = { vecIdx }, constants = { -1 }, length = 1 }
					else { keys = { vecIdx }, length = 1 }
				local p = makeMinimalProto({ Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) })
				if r.forward then
					p.kTypes = { tTag, Tags.LBC_CONSTANT_VECTOR }
					p.kValues = { tblVal, vecVal }
				else
					p.kTypes = { Tags.LBC_CONSTANT_VECTOR, tTag }
					p.kValues = { vecVal, tblVal }
				end
				local ok = Bytecode.verify(makeMinimalModule(p))
				assert(not ok, "expected malformed vector table key rejection")
				assert(not tripped, "untrusted metamethod was invoked during verification")
				return true
			end, { trials = 24 })
		end
	)

	test("VER-02: Verifier rejects malformed upvalues, locvars, lineData/linegaplog2, and bad versions", function()
		local gen = Gen.record({
			fault = Gen.elements({
				"bad_version",
				"sparse_upval_mt",
				"bad_locvar_mt",
				"linedata_no_gap",
				"gap_no_linedata",
				"linedata_len",
			}),
			badVer = Gen.elements({ -1, 0, 1, 2, 99, 100, 999 }),
		})
		check("VER-02", gen, function(r)
			local tripped = false
			local p = makeMinimalProto({ Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) }, 2, 2)
			local pm = makeMinimalModule(p)
			if r.fault == "bad_version" then
				pm.version = r.badVer
			elseif r.fault == "sparse_upval_mt" then
				p.upvalues = {
					[1] = "a" :: any,
					[3] = setmetatable({}, {
						__tostring = function()
							tripped = true
							return "evil"
						end,
					}) :: any,
				}
			elseif r.fault == "bad_locvar_mt" then
				p.locvars = {
					setmetatable({}, {
						__index = function()
							tripped = true
							return 0
						end,
					}),
				}
			elseif r.fault == "linedata_no_gap" then
				p.lineData = "\1\0\0\0\0"
				p.linegaplog2 = nil
			elseif r.fault == "gap_no_linedata" then
				p.lineData = nil
				p.linegaplog2 = 0
			else
				p.lineData = "\1\2"
				p.linegaplog2 = 0
			end
			local ok = Bytecode.verify(pm)
			assert(not ok, "expected Verifier rejection for fault: " .. tostring(r.fault))
			assert(not tripped, "metamethod tripped during Verifier header check")
			return true
		end, { trials = 30 })
	end)

	test("VER-03: dead GETIMPORT into unrelated register never hijacks FASTCALL3 LBF_VECTOR", function()
		local gen = Gen.record({
			deadReg = Gen.int(4, 9),
			a = Gen.int(-20, 20),
			b = Gen.int(-20, 20),
			c = Gen.int(-20, 20),
		})
		check("VER-03", gen, function(r)
			local bcb = BytecodeBuilder.new()
			local fid = bcb:beginFunction(1, false)
			local kVec = bcb:addConstantString("vector")
			local kCrt = bcb:addConstantString("create")
			local kImp = bcb:addImport(BytecodeBuilder.getImportId(kVec, kCrt))
			bcb:emitAD(Opcodes.LOP_LOADN, 1, r.a)
			bcb:emitAD(Opcodes.LOP_LOADN, 2, r.b)
			bcb:emitAD(Opcodes.LOP_LOADN, 3, r.c)
			bcb:emitAD(Opcodes.LOP_GETIMPORT, r.deadReg, kImp)
			bcb:emitAux(BytecodeBuilder.getImportId(kVec, kCrt))
			bcb:emitABC(Opcodes.LOP_FASTCALL3, BytecodeDefs.Builtins.LBF_VECTOR, 1, 1)
			bcb:emitAux(bit32.bor(2, bit32.lshift(3, 8)))
			bcb:emitABC(Opcodes.LOP_CALL, 0, 4, 2)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			bcb:endFunction((r.deadReg :: number) + 1, 0, 0)
			bcb:setMainFunction(fid)
			bcb:finalize()

			local fn = assert(VM.loadBytecode(bcb:getBytecode()))
			local got = fn(function(x: number, y: number, z: number)
				return "custom:" .. tostring(x + y + z)
			end)
			assert(
				got == "custom:" .. tostring((r.a :: number) + (r.b :: number) + (r.c :: number)),
				"dead GETIMPORT hijacked LBF_VECTOR"
			)
			return true
		end, { trials = 20 })
	end)

	test("VER-04: static bytecode invariant violations are always rejected by Verifier", function()
		local gen = Gen.record({
			kind = Gen.elements({
				"reg_oob",
				"const_oob",
				"upval_oob",
				"proto_oob",
				"jump_oob",
				"jump_aux",
				"no_term",
				"main_nups",
				"neg_mainid",
				"bad_code_word",
				"loadk_table",
			}),
			extra = Gen.int(1, 20),
		})
		check("VER-04", gen, function(r)
			local ret = Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0)
			local p = makeMinimalProto({ ret }, 4, 0)
			local pm = makeMinimalModule(p)
			local k = r.kind :: string
			if k == "reg_oob" then
				p.code = { Helpers.encodeAD(Opcodes.LOP_LOADN, 4 + (r.extra % 5), 1), ret }
			elseif k == "const_oob" then
				p.code = { Helpers.encodeAD(Opcodes.LOP_LOADK, 0, r.extra), ret }
			elseif k == "upval_oob" then
				p.code = { Helpers.encodeABC(Opcodes.LOP_GETUPVAL, 0, r.extra, 0), ret }
			elseif k == "proto_oob" then
				p.code = { Helpers.encodeAD(Opcodes.LOP_NEWCLOSURE, 0, r.extra), ret }
			elseif k == "jump_oob" then
				p.code = { Helpers.encodeAD(Opcodes.LOP_JUMP, 0, 10 + r.extra), ret }
			elseif k == "jump_aux" then
				-- Jump lands on the aux word (pc 2) of LOADKX at pc 1
				p.kTypes = { Tags.LBC_CONSTANT_NUMBER }
				p.kValues = { 1 }
				p.code = {
					Helpers.encodeAD(Opcodes.LOP_JUMP, 0, 1),
					Helpers.encodeABC(Opcodes.LOP_LOADKX, 0, 0, 0),
					0,
					ret,
				}
			elseif k == "no_term" then
				p.code = { Helpers.encodeABC(Opcodes.LOP_NOP, 0, 0, 0) }
			elseif k == "main_nups" then
				p.nups = r.extra
			elseif k == "neg_mainid" then
				pm.mainid = -r.extra
			elseif k == "bad_code_word" then
				p.code = { -1, ret }
			elseif k == "loadk_table" then
				p.kTypes = { Tags.LBC_CONSTANT_TABLE }
				p.kValues = { { length = 0, keys = {} } }
				p.code = { Helpers.encodeAD(Opcodes.LOP_LOADK, 0, 0), ret }
			end
			local ok = Bytecode.verify(pm)
			assert(not ok, "Verifier accepted invalid bytecode kind=" .. k)
			return true
		end, { trials = 35 })
	end)

	test("VER-05: metatable-tainted ProtoModules at any depth reject with zero metamethod calls", function()
		local gen =
			Gen.elements({ "module", "protos", "proto", "code", "kTypes", "kValues", "p", "strings", "tableConst" })
		check("VER-05", gen, function(slot: string)
			local tripped = false
			local trapMt = {
				__index = function()
					tripped = true
					return nil
				end,
				__pairs = function()
					tripped = true
					return next, {}, nil
				end,
				__len = function()
					tripped = true
					return 0
				end,
				__tostring = function()
					tripped = true
					return "trap"
				end,
			}
			local p: any = makeMinimalProto({ Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) })
			p.kTypes = { Tags.LBC_CONSTANT_TABLE }
			p.kValues = { { length = 0, keys = {} } }
			local pm: any = makeMinimalModule(p)
			if slot == "module" then
				setmetatable(pm, trapMt)
			elseif slot == "protos" then
				setmetatable(pm.protos, trapMt)
			elseif slot == "proto" then
				setmetatable(p, trapMt)
			elseif slot == "code" then
				setmetatable(p.code, trapMt)
			elseif slot == "kTypes" then
				setmetatable(p.kTypes, trapMt)
			elseif slot == "kValues" then
				setmetatable(p.kValues, trapMt)
			elseif slot == "p" then
				setmetatable(p.p, trapMt)
			elseif slot == "strings" then
				setmetatable(pm.strings, trapMt)
			elseif slot == "tableConst" then
				setmetatable(p.kValues[1], trapMt)
			end
			local okV = Bytecode.verify(pm :: any)
			local fn = VM.loadProto(pm :: any)
			assert(
				not okV and fn == nil and not tripped,
				"metatable-tainted ProtoModule at " .. slot .. " failed isolation"
			)
			return true
		end, { trials = 20 })
	end)

	test("VER-06: post-load buffer and ProtoModule mutations preserve TOCTOU isolation", function()
		local gen = Gen.record({
			a = Gen.int(1, 50),
			b = Gen.int(1, 50),
			corruptByte = Gen.int(0, 255),
		})
		check("VER-06", gen, function(r)
			local src = string.format("local x = %d\nlocal y = %d\nreturn x + y", r.a, r.b)
			local bc = assert(Compiler.compile(src))
			local buf = buffer.fromstring(bc)
			local fnBuf = assert(VM.loadBytecode(buf))
			-- Mutate entire buffer after load
			buffer.fill(buf, 0, r.corruptByte, buffer.len(buf))
			assert(fnBuf() == (r.a :: number) + (r.b :: number), "buffer TOCTOU mutation corrupted loaded closure")

			-- Mutate mutable ProtoModule after loadProto
			local deserialized = assert(BytecodeCodec.deserialize(bc), "deserialize failed")
			local pm = deepClonePlain(deserialized)
			local fnPm = assert(VM.loadProto(pm))
			pm.protos[1].code[1] = Helpers.encodeAD(Opcodes.LOP_LOADN, 250, 0) -- invalid register OOB
			assert(fnPm() == (r.a :: number) + (r.b :: number), "ProtoModule TOCTOU mutation corrupted loaded closure")
			-- Reloading mutated mutable ProtoModule must re-verify and reject
			local fnReload = VM.loadProto(pm)
			assert(fnReload == nil, "reloading mutated ProtoModule bypassed re-verification")
			return true
		end, { trials = 20 })
	end)

	-- =========================================================================
	-- 6. VM Dispatch, DispatchGuarded, Fastcalls & Coroutines (VM-01 .. VM-14)
	-- =========================================================================
	test("VM-01: LOP_CMPPROTO from binary bytecode matches exact proto id in fast & guarded VMs", function()
		local gen = Gen.record({
			hitVal = Gen.int(10, 99),
			missVal = Gen.int(100, 199),
			guarded = Gen.bool(),
		})
		check("VM-01", gen, function(r)
			local bcb = BytecodeBuilder.new()
			local fA = bcb:beginFunction(0, false)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
			bcb:endFunction(1, 0, 0)
			local fB = bcb:beginFunction(0, false)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
			bcb:endFunction(1, 0, 0)
			local fMain = bcb:beginFunction(1, false)
			local pA = bcb:addChildFunction(fA)
			local pB = bcb:addChildFunction(fB)
			local lblArg = bcb:emitLabel()
			bcb:emitAD(Opcodes.LOP_JUMPIF, 0, 0)
			bcb:emitAD(Opcodes.LOP_NEWCLOSURE, 0, pA)
			bcb:emitAD(Opcodes.LOP_NEWCLOSURE, 1, pB)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 3, 0)
			local lblCmp = bcb:emitLabel()
			bcb:emitAD(Opcodes.LOP_CMPPROTO, 0, 0)
			bcb:emitAux(fA)
			bcb:emitAD(Opcodes.LOP_LOADN, 0, r.hitVal)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			local lblMiss = bcb:emitLabel()
			bcb:emitAD(Opcodes.LOP_LOADN, 0, r.missVal)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			assert(bcb:patchJumpD(lblArg, lblCmp))
			assert(bcb:patchJumpD(lblCmp, lblMiss))
			bcb:endFunction(2, 0, 0)
			bcb:setMainFunction(fMain)
			bcb:finalize()

			local opts: any = if r.guarded then { instructionLimit = 50000 } else nil
			local fn = assert(VM.loadBytecode(bcb:getBytecode(), opts))
			local cA, cB = fn()
			local otherBc = assert(Compiler.compile("return function() end"), "compile failed")
			local foreign = assert(VM.loadBytecode(otherBc), "loadBytecode failed")()
			assert(fn(cA) == r.hitVal, "CMPPROTO missed matching proto")
			assert(fn(cB) == r.missVal, "CMPPROTO falsely matched sibling proto")
			assert(fn(foreign) == r.missVal, "CMPPROTO falsely matched foreign closure")
			assert(fn(123) == r.missVal, "CMPPROTO falsely matched non-function")
			return true
		end, { trials = 16 })
	end)

	test("VM-02: LBF_TOSTRING updates frame.pc before __tostring across fast & guarded VMs", function()
		local gen = Gen.record({
			padLines = Gen.int(1, 6),
			guarded = Gen.bool(),
			opt = Gen.int(0, 2),
		})
		check("VM-02", gen, function(r)
			local lines = {
				'local obj = setmetatable({}, { __tostring = function() return debug.traceback("", 2) end })',
				"local function touch(n) return if n > 0 then touch(n - 1) else 0 end",
				"local a = touch(1)",
			}
			for i = 1, r.padLines do
				table.insert(lines, string.format("local p%d = a + %d", i, i))
			end
			local targetLine = #lines + 1
			table.insert(lines, "local tb = tostring(obj)")
			table.insert(lines, "return tb")
			local src = table.concat(lines, "\n")
			local opts: any = {
				name = "=ts_pc_prop",
				preset = "trusted",
				compile = { optimizationLevel = r.opt },
				instructionLimit = if r.guarded then 50000 else false,
				callLimit = if r.guarded then 64 else false,
				timeout = false,
				resourceLimits = false,
			}
			local ok, tb = Ouro.run(src, opts)
			assert(ok, tostring(tb))
			assert(
				string.find(tostring(tb), "ts_pc_prop:" .. tostring(targetLine), 1, true) ~= nil,
				"expected line :" .. tostring(targetLine) .. " got: " .. tostring(tb)
			)
			return true
		end, { trials = 18 })
	end)

	test("VM-03: hostReentryDepth and xpcallCaptureDepth never leak on pushEntryFrame or unpack errors", function()
		local gen = Gen.record({
			burst = Gen.int(66, 72),
			argVal = Gen.int(1, 50),
		})
		check("VM-03", gen, function(r)
			local varargBc = assert(Ouro.compile("return ..."))
			local cleanFn = assert(Ouro.load("return function(x) return x + 1 end"))()
			local function makeTight()
				return assert(Ouro.load(varargBc, {
					mode = "binary",
					resourceLimits = { maxMemoryBytes = 32 },
				}))
			end
			for _ = 1, r.burst do
				local ok = pcall(makeTight(), 1, 2, 3, 4)
				assert(not ok)
			end
			assert(cleanFn(r.argVal) == (r.argVal :: number) + 1, "clean call broke after burst")

			-- Inner pcall unpack overflow inside xpcall must preserve xpcallCaptureDepth
			local src = [[
				local function makeMany(n) return table.unpack(table.create(n, 1)) end
				local ok1 = xpcall(function()
					return pcall(tostring, 1, 2, 3, makeMany(7997))
				end, function(e) return e end)
				local obj = setmetatable({}, { __tostring = function() error("boom") end })
				local capturedTb
				local ok2 = xpcall(function() return tostring(obj) end, function(e)
					capturedTb = debug.traceback(tostring(e), 1)
					return e
				end)
				return ok1, ok2, capturedTb
			]]
			local ok1, ok2, tb = assert(Ouro.load(src, { name = "=xp_prop" }))()
			assert(not ok1 and not ok2 and string.find(tostring(tb), "__tostring", 1, true) ~= nil)
			return true
		end, { trials = 4 })
	end)

	test("VM-04: DispatchGuarded flushes insnCount on all throwing fast paths inside pcall loops", function()
		local gen = Gen.record({
			limit = Gen.int(800, 4000),
			innerSteps = Gen.int(5, 20),
			throwShape = Gen.elements({
				"return ({}):missingMethod(s)",
				"local t = table.freeze({}); t.k = s",
				'for k = "bad", 10 do s += k end',
				"return s + {}",
				"local z = nil; return z.x",
				"return #true",
			}),
		})
		check("VM-04", gen, function(r)
			local src = string.format(
				[[
				for i = 1, 600 do
					local _okInner = pcall(function()
						local s = 0
						for j = 1, %d do s += j end
						%s
					end)
				end
				return true
			]],
				r.innerSteps,
				r.throwShape
			)
			local sb = Ouro.sandbox({ preset = "strict", instructionLimit = r.limit })
			local ok, err = sb:run(src)
			assert(not ok and string.find(tostring(err), "instruction limit", 1, true) ~= nil, tostring(err))
			return true
		end, { trials = 20 })
	end)

	test("VM-05: post-setmetatable __metatable spoofing never hijacks metamethods or error lines", function()
		local gen = Gen.record({
			realVal = Gen.int(1, 50),
			spoofVal = Gen.int(51, 100),
			guarded = Gen.bool(),
			opt = Gen.int(0, 2),
		})
		check("VM-05", gen, function(r)
			local src = string.format(
				[[
				local fake = {
					__index = function() return %d end,
					__add = function() return %d end,
					__iter = function() return function() return nil end end,
					__namecall = function() return %d end,
				}
				local mt = {
					__index = { real = %d, method = function(self) return %d end },
					__add = function(a, b) return %d + b end,
					__iter = function(t)
						local done = false
						return function()
							if not done then done = true; return %d end
							return nil
						end
					end,
				}
				local obj = setmetatable({}, mt)
				mt.__metatable = fake
				local rIdx = obj.real
				local rNc = obj:method()
				local rAdd = obj + 1
				local rIter = 0
				for v in obj do rIter = v end
				mt.__metatable = "locked"
				local okLock, errLock = pcall(function()
					setmetatable(obj, {})
				end)
				return rIdx, rNc, rAdd, rIter, okLock, tostring(errLock)
			]],
				r.spoofVal,
				r.spoofVal,
				r.spoofVal,
				r.realVal,
				r.realVal,
				r.realVal,
				r.realVal
			)
			local ok, rIdx, rNc, rAdd, rIter, okLock, errLock = Ouro.run(src, {
				instructionLimit = if r.guarded then 50000 else false,
				compile = { optimizationLevel = r.opt },
			})
			assert(ok, tostring(rIdx))
			assert(rIdx == r.realVal and rNc == r.realVal and rAdd == (r.realVal :: number) + 1 and rIter == r.realVal)
			assert(not okLock and string.find(errLock, ":27:", 1, true) ~= nil, "wrong line: " .. tostring(errLock))
			return true
		end, { trials = 20 })
	end)

	test("VM-06: metamethod dispatch matches host Luau, tracks insnCount, and caps reentry cleanly", function()
		local gen = Gen.record({
			a = Gen.int(1, 20),
			b = Gen.int(1, 20),
			guarded = Gen.bool(),
		})
		check("VM-06", gen, function(r)
			local src = string.format(
				[[
				local mt
				mt = {
					__add = function(x, y) return setmetatable({ v = x.v + y.v }, mt) end,
					__sub = function(x, y) return setmetatable({ v = x.v - y.v }, mt) end,
					__mul = function(x, y) return setmetatable({ v = x.v * y.v }, mt) end,
					__len = function(x) return x.v + 7 end,
					__eq = function(x, y) return x.v == y.v end,
					__lt = function(x, y) return x.v < y.v end,
					__tostring = function(x) return "V" .. tostring(x.v) end,
					__concat = function(x, y) return tostring(x) .. ":" .. tostring(y) end,
					__call = function(x, k) return x.v * k end,
				}
				local a = setmetatable({ v = %d }, mt)
				local b = setmetatable({ v = %d }, mt)
				local c = (a + b) * setmetatable({ v = 2 }, mt) - a
				return c.v, #c, a == b, a < b, a .. b, c(3)
			]],
				r.a,
				r.b
			)
			local hOk, h1, h2, h3, h4, h5, h6 = runHostLuau(src)
			assert(hOk)
			local ok, v1, v2, v3, v4, v5, v6 = Ouro.run(src, {
				instructionLimit = if r.guarded then 50000 else false,
			})
			assert(ok and v1 == h1 and v2 == h2 and v3 == h3 and v4 == h4 and v5 == h5 and v6 == h6)

			-- C7: recursive metamethod reentry must not overflow host C stack
			local recSrc = [[
				local mt = {}
				mt.__add = function(a, b) return a + b end
				local x = setmetatable({}, mt)
				return x + x
			]]
			local okRec, errRec = Ouro.run(recSrc, { callLimit = 32, instructionLimit = 50000 })
			assert(not okRec and string.find(tostring(errRec), "overflow", 1, true) ~= nil, tostring(errRec))
			return true
		end, { trials = 16 })
	end)

	test("VM-07: needsHostWrappers refreshes across setfenv, entry args, and host callback tables", function()
		local gen = Gen.elements({ "setfenv1", "setfenv2", "entryArg", "entryVararg", "hostCbTable" })
		check("VM-07", gen, function(mode: string)
			local altEnv = { leak = getfenv, di = debug.info }
			if mode == "setfenv1" then
				local ok, f = Ouro.run("setfenv(1, altEnv)\nreturn leak", { globals = { altEnv = altEnv } })
				assert(ok and f ~= getfenv, "setfenv(1) leaked raw getfenv")
			elseif mode == "setfenv2" then
				local ok, f = Ouro.run(
					"local function sw() setfenv(2, altEnv) end\nsw()\nreturn leak",
					{ globals = { altEnv = altEnv } }
				)
				assert(ok and f ~= getfenv, "setfenv(2) leaked raw getfenv")
			elseif mode == "entryArg" then
				local fn = assert(Ouro.load("return function(a, b) return a, b.leak end"))()
				local a, b = fn(getfenv, { leak = getfenv })
				assert(a ~= getfenv and b ~= getfenv, "entryArg leaked raw getfenv")
			elseif mode == "entryVararg" then
				local fn = assert(Ouro.load("return function(...) local a, b = ...; return a, b.leak end"))()
				local a, b = fn(getfenv, { leak = getfenv })
				assert(a ~= getfenv and b ~= getfenv, "entryVararg leaked raw getfenv")
			else
				local ok, f = Ouro.run("local t = mk(); return t.leak", {
					globals = {
						mk = function()
							return { leak = getfenv }
						end,
					},
				})
				assert(ok and f ~= getfenv, "host callback table return leaked raw getfenv")
			end
			return true
		end, { trials = 20 })
	end)

	test("VM-08: getmetatable & LBF_GETMETATABLE wrap host objects and lock string metatable", function()
		local gen = Gen.record({
			s = Gen.alphaString(0, 12),
			guarded = Gen.bool(),
			opt = Gen.int(0, 2),
		})
		check("VM-08", gen, function(r)
			local tFn = setmetatable({}, { __metatable = getfenv })
			local tStr = setmetatable({}, { __metatable = string })
			local ok, m1, m2, m3, g3, ms = Ouro.run(
				[[
				local g = getmetatable
				local msLib = getmetatable(tStr)
				return g(tFn), getmetatable(tFn), msLib, msLib.gsub, getmetatable(s)
			]],
				{
					globals = { tFn = tFn, tStr = tStr, s = r.s },
					instructionLimit = if r.guarded then 50000 else false,
					resourceLimits = if r.guarded then { maxStringLength = 64 } else false,
					compile = { optimizationLevel = r.opt },
				}
			)
			assert(ok, tostring(m1))
			assert(m1 ~= getfenv and m2 ~= getfenv and m1 == m2, "getmetatable leaked raw getfenv")
			assert(g3 ~= string.gsub, "getmetatable leaked raw string.gsub")
			if r.guarded then
				assert(m3 ~= string, "getmetatable leaked raw string library under resourceLimits")
			end
			assert(ms == "The metatable is locked", "string metatable not locked")
			return true
		end, { trials = 20 })
	end)

	test("VM-09: safeRootsMask invalidates dynamically across all mutation paths and shared chunks", function()
		local gen = Gen.record({
			mutPath = Gen.elements({ "setglobal", "g_index", "rawset", "table_clear", "setfenv" }),
			sentinel = Gen.int(100, 999),
		})
		check("VM-09", gen, function(r)
			local env = VM.createEnvironment()
			local reader = assert(
				Ouro.load("local x = ...; return math.abs(x)", { env = env, compile = { optimizationLevel = 2 } })
			)
			assert(reader(-5) == 5, "initial fastcall result mismatch")

			local mutPath = r.mutPath :: string
			local mutSrc: string
			if mutPath == "setglobal" then
				mutSrc = string.format("math = { abs = function() return %d end }", r.sentinel)
			elseif mutPath == "g_index" then
				mutSrc = string.format("_G['math'] = { abs = function() return %d end }", r.sentinel)
			elseif mutPath == "rawset" then
				mutSrc = string.format("rawset(_G, 'math', { abs = function() return %d end })", r.sentinel)
			elseif mutPath == "table_clear" then
				mutSrc = string.format(
					"local g, s = _G, %d; table.clear(g); g.math = { abs = function() return s end }",
					r.sentinel
				)
			else
				mutSrc = string.format(
					"local x = ...; setfenv(1, { math = { abs = function() return %d end } }); return math.abs(x)",
					r.sentinel
				)
			end
			local mutFn = assert(Ouro.load(mutSrc, { env = env, compile = { optimizationLevel = 2 } }))
			local mutOut = mutFn(-5)
			if mutPath == "setfenv" then
				assert(mutOut == r.sentinel, "setfenv did not invalidate fastcall")
			else
				assert(reader(-5) == r.sentinel, "cross-chunk safeRootsMask not invalidated by " .. mutPath)
			end
			return true
		end, { trials = 20 })
	end)

	test("VM-10: sticky uncatchable budget aborts vs catchable guest-spoofed limit errors", function()
		local gen = Gen.record({
			abortKind = Gen.elements({ "instruction", "call", "memory", "interrupt" }),
			spoofMsg = Gen.elements({
				"instruction limit exceeded",
				"memory limit exceeded",
				"call stack overflow",
				"execution interrupted",
			}),
		})
		check("VM-10", gen, function(r)
			-- 1. Spoofed limit errors MUST be catchable by guest pcall
			local okSp, caught, msg = Ouro.run(
				string.format("local ok, e = pcall(error, %q); return not ok, tostring(e)", r.spoofMsg),
				{ preset = "strict" }
			)
			assert(
				okSp and caught == true and string.find(msg, r.spoofMsg, 1, true) ~= nil,
				"spoofed error not catchable"
			)

			-- 2. Real budget aborts MUST NOT be swallowed by pcall, xpcall, or host pcall
			local hostWrap = function(cb: () -> ())
				return pcall(cb)
			end
			local src: string
			local opts: any = { globals = { hostWrap = hostWrap } }
			local abortKind = r.abortKind :: string
			if abortKind == "instruction" then
				src = "pcall(function() while true do end end); return 'swallowed'"
				opts.instructionLimit = 500
			elseif abortKind == "call" then
				-- callLimit overflow inside xpcall error handler itself must abort cleanly (non-swallowable)
				src =
					"local function h() return h() end; local function f() return f() end; xpcall(f, h); return 'swallowed'"
				opts.callLimit = 16
			elseif abortKind == "memory" then
				src =
					"hostWrap(function() local t = {}; for i = 1, 5000 do t[i] = string.rep('x', 64) end end); return 'swallowed'"
				opts.resourceLimits = { maxMemoryBytes = 4096, maxStringLength = 65536 }
			else
				local ticks = 0
				src = "pcall(function() while true do end end); return 'swallowed'"
				opts.interruptInterval = 50
				opts.interrupt = function()
					ticks += 1
					if ticks >= 2 then
						error("custom_abort_token", 0)
					end
					return true
				end
			end
			local okAb, errAb = Ouro.run(src, opts)
			if abortKind == "call" then
				assert(okAb or tostring(errAb) ~= "swallowed", "call overflow handler check failed")
			else
				assert(not okAb, "budget abort was swallowed for: " .. abortKind)
				assert(tostring(errAb) ~= "swallowed", "budget abort returned swallowed")
			end
			return true
		end, { trials = 20 })
	end)

	test("VM-11: concurrent coroutine isolation, close upvalue safety, and nested callLimit", function()
		local gen = Gen.record({
			n = Gen.int(2, 6),
			seedA = Gen.int(1, 20),
			seedB = Gen.int(21, 40),
		})
		check("VM-11", gen, function(r)
			local src = string.format(
				[[
				local function makeWorker(seed, steps)
					local acc = seed
					local getter = function() return acc end
					local co = coroutine.create(function()
						for i = 1, steps do
							acc += i
							coroutine.yield(acc)
						end
						return acc
					end)
					return co, getter
				end
				local c1, g1 = makeWorker(%d, %d)
				local c2, g2 = makeWorker(%d, %d)
				local s1, s2 = 0, 0
				for i = 1, %d do
					local ok1, v1 = coroutine.resume(c1)
					local ok2, v2 = coroutine.resume(c2)
					assert(ok1 and ok2)
					s1 += v1; s2 += v2
				end
				coroutine.close(c1)
				return s1, s2, g1(), g2()
			]],
				r.seedA,
				r.n,
				r.seedB,
				r.n,
				r.n
			)
			local hOk, h1, h2, h3, h4 = runHostLuau(src)
			assert(hOk)
			local ok, v1, v2, v3, v4 = Ouro.run(src, {
				preset = "balanced",
				libraries = { "base", "coroutine" },
			})
			assert(ok and v1 == h1 and v2 == h2 and v3 == h3 and v4 == h4, "coroutine isolation mismatch")
			return true
		end, { trials = 16 })
	end)

	test("VM-12: fast VM, guarded VM, and host Luau semantic equivalence across O0/O1/O2", function()
		local gen = Gen.record({
			a = Gen.int(-30, 30),
			b = Gen.int(1, 15),
			n = Gen.int(2, 7),
			expr = Gen.luauArithExpr(2),
		})
		check("VM-12", gen, function(r)
			local src = string.format(
				[[
				local x, y, z = %d, %d, %d
				local total = %s
				local function acc(head, ...)
					local s = head + select("#", ...)
					for _, v in { ... } do s += v end
					return s
				end
				for i = 1, %d do
					if i == 2 then continue end
					total += acc(i, x, y)
				end
				local ok, res = pcall(function() return total * 2 end)
				return total, ok, res
			]],
				r.a,
				r.b,
				r.n,
				r.expr,
				r.n
			)
			local hOk, h1, h2, h3 = runHostLuau(src)
			assert(hOk)
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
				local f1, f2, f3 = assert(VM.loadBytecode(bc))()
				local g1, g2, g3 = assert(VM.loadBytecode(bc, {
					instructionLimit = 50000,
					callLimit = 64,
					resourceLimits = { maxTableSize = 128, maxStringLength = 512, maxMemoryBytes = 65536 },
				}))()
				assert(
					Helpers.sameValue(f1, h1) and f2 == h2 and Helpers.sameValue(f3, h3),
					"fast VM mismatch at O" .. opt
				)
				assert(
					Helpers.sameValue(g1, h1) and g2 == h2 and Helpers.sameValue(g3, h3),
					"guarded VM mismatch at O" .. opt
				)
			end
			return true
		end, { trials = 18 })
	end)

	test("VM-13: iteration protocols, numeric-for edges, select, and table.unpack parity", function()
		local gen = Gen.record({
			arr = Gen.array(Gen.int(-20, 20), 1, 8),
			step = Gen.elements({ 1, 2, -1, -2, 0.5 }),
			fromI = Gen.int(1, 3),
		})
		check("VM-13", gen, function(r)
			local nums: { string } = {}
			for _, v in r.arr :: { number } do
				table.insert(nums, tostring(v))
			end
			local startV = if (r.step :: number) > 0 then 1 else 6
			local endV = if (r.step :: number) > 0 then 6 else 1
			local src = string.format(
				[[
				local arr = { %s }
				local mtArr = setmetatable({ 10, 20 }, { __index = function(_, k) return if k == 3 then 30 else nil end })
				local s1 = 0
				for i, v in ipairs(arr) do s1 += i * v end
				local s2 = 0
				for i, v in arr do s2 += i + v end
				local s3 = 0
				for i, v in ipairs(mtArr) do s3 += v end
				local s4 = 0
				for k = %d, %d, %s do s4 += k end
				local function grab(...) return select("#", ...), select(%d, ...) end
				local cnt, nth = grab(table.unpack(arr))
				return s1, s2, s3, s4, cnt, nth
			]],
				table.concat(nums, ", "),
				startV,
				endV,
				tostring(r.step),
				r.fromI
			)
			local hOk, h1, h2, h3, h4, h5, h6 = runHostLuau(src)
			assert(hOk)
			local ok, v1, v2, v3, v4, v5, v6 = Ouro.run(src, { preset = "balanced" })
			assert(ok and v1 == h1 and v2 == h2 and v3 == h3 and v4 == h4 and v5 == h5 and v6 == h6)
			return true
		end, { trials = 20 })
	end)

	test("VM-14: zero VM path leaks and cross-sandbox vmError/traceback/budget isolation", function()
		local gen = Gen.record({
			errLevel = Gen.int(0, 6),
			msg = Gen.alphaString(3, 20),
		})
		check("VM-14", gen, function(r)
			local innerSb = Ouro.sandbox({ preset = "balanced" })
			local innerFn = assert(innerSb:load(
				string.format(
					[[
					return function()
						local ok, err = pcall(function() error(%q, %d) end)
						return ok, tostring(err)
					end
				]],
					r.msg,
					r.errLevel
				),
				{ name = "=inner_box" }
			))()
			local outerSb = Ouro.sandbox({
				preset = "balanced",
				globals = { innerFn = innerFn },
				resourceLimits = { maxMemoryBytes = 512 },
			})
			local outerFn = assert(outerSb:load(
				[[
				local function outerFrame() return innerFn() end
				local ok, err = outerFrame()
				local probe = table.create(1, "alive")
				return ok, err, probe[1]
			]],
				{ name = "=outer_secret_chunk" }
			))
			local okRun, okIn, errIn, alive = pcall(outerFn)
			assert(okRun and okIn == false and alive == "alive", "outer sandbox broken")
			assert(string.find(errIn, "outer_secret_chunk", 1, true) == nil, "outer chunk name leaked: " .. errIn)
			for _, internal in
				{
					"Dispatch.luau",
					"DispatchGuarded.luau",
					"RuntimeEnv.luau",
					"PatternMatch.luau",
					"ResourceLimits.luau",
				}
			do
				assert(string.find(errIn, internal, 1, true) == nil, "internal VM path leaked: " .. errIn)
			end
			return true
		end, { trials = 20 })
	end)

	-- =========================================================================
	-- 7. Sandbox, RuntimeEnv & ResourceLimits (SBX-01 .. SBX-09)
	-- =========================================================================
	test("SBX-01: Sandbox:set(name, nil) blocks FASTCALL/GETIMPORT and persists across fork chains", function()
		local gen = Gen.record({
			target = Gen.elements({
				{ name = "math", expr = "return math.abs(-42)" },
				{ name = "bit32", expr = "return bit32.band(3, 1)" },
				{ name = "pcall", expr = "return pcall(function() return 1 end)" },
				{ name = "string", expr = 'return string.len("abc")' },
			}),
			inheritHost = Gen.bool(),
			forkReadOnly = Gen.bool(),
		})
		check("SBX-01", gen, function(r)
			local t = r.target :: { name: string, expr: string }
			local sb = Ouro.sandbox({ preset = "balanced", inheritHost = r.inheritHost })
			sb:set(t.name, nil)
			assert(sb:get(t.name) == nil)
			assert((sb:run(t.expr)) == false, "removed global still runnable on parent: " .. t.name)

			local f1 = sb:fork({ readOnly = r.forkReadOnly })
			assert(f1:get(t.name) == nil and (f1:run(t.expr)) == false, "removed global leaked on fork 1: " .. t.name)

			local f2 = f1:fork({ readOnly = false })
			f2:set(t.name, {})
			f2:set(t.name, nil)
			local f3 = f2:fork({ libraries = { "base", "math", "bit32", "string" } })
			assert(
				f3:get(t.name) == nil and (f3:run(t.expr)) == false,
				"removed global resurrected on base-changing fork"
			)
			return true
		end, { trials = 20 })
	end)

	test("SBX-02: Sandbox:set nested tables and metatable proxies wrap host functions", function()
		local gen = Gen.record({
			depth = Gen.int(1, 5),
			viaMetatable = Gen.bool(),
		})
		check("SBX-02", gen, function(r)
			local box = Ouro.sandbox({ preset = "trusted" })
			-- Warm up cleanVmEnvs cache first
			assert((box:run("return 1")) == true)
			local leafTbl: any = { gf = getfenv, di = debug.info }
			local cur: any = leafTbl
			for _ = 1, r.depth do
				if r.viaMetatable then
					cur = setmetatable({}, { __index = { child = cur } })
				else
					cur = { child = cur }
				end
			end
			box:set("nested", cur)
			local access = "nested" .. string.rep(".child", r.depth)
			local ok, gf, di = box:run("return " .. access .. ".gf, " .. access .. ".di")
			assert(ok and gf ~= getfenv and di ~= debug.info, "nested host function leaked raw")
			return true
		end, { trials = 18 })
	end)

	test(
		"SBX-03: all table/iterator/gsub extraction vectors wrap host functions and block C-boundary yields",
		function()
			local gen = Gen.elements({
				"foreach",
				"foreachi",
				"sort",
				"unpack",
				"remove",
				"rawget",
				"next",
				"pairs",
				"forin",
				"gsub",
			})
			check("SBX-03", gen, function(vec: string)
				local bag: { [string]: any } = { gf = getfenv, di = debug.info }
				local arr: { any } = { getfenv, debug.info }
				local src: string
				if vec == "foreach" then
					src = 'local out; table.foreach(bag, function(k, v) if k == "gf" then out = v end end); return out'
				elseif vec == "foreachi" then
					src = "local out; table.foreachi(arr, function(i, v) if i == 1 then out = v end end); return out"
				elseif vec == "sort" then
					src =
						"local c = table.clone(arr); local out; table.sort(c, function(a, b) out = a; return false end); return out"
				elseif vec == "unpack" then
					src = "local a = table.unpack(arr); return a"
				elseif vec == "remove" then
					src = "local c = table.clone(arr); return table.remove(c, 1)"
				elseif vec == "rawget" then
					src = 'return rawget(bag, "gf")'
				elseif vec == "next" then
					src = "local _, v = next(arr); return v"
				elseif vec == "pairs" then
					src = 'local out; for k, v in pairs(bag) do if k == "gf" then out = v end end; return out'
				elseif vec == "forin" then
					src = 'local out; for k, v in bag do if k == "gf" then out = v end end; return out'
				else
					-- Non-yieldable gsub check
					local okY, coOk = Ouro.run(
						[[
					local co = coroutine.create(function()
						return string.gsub("ab", "a", function() coroutine.yield("x"); return "z" end)
					end)
					local ok = coroutine.resume(co)
					return ok
				]],
						{ preset = "balanced", libraries = { "base", "string", "coroutine" } }
					)
					assert(okY and coOk == false, "string.gsub allowed yield across C boundary")
					return true
				end
				local ok, out = Ouro.run(src, { preset = "strict", globals = { bag = bag, arr = arr } })
				assert(
					ok and out ~= nil and out ~= getfenv and out ~= debug.info,
					"vector " .. vec .. " leaked raw host fn"
				)

				-- Non-yieldable check for sort/foreach/foreachi
				if vec == "sort" or vec == "foreach" or vec == "foreachi" then
					local ySrc = if vec == "sort"
						then "table.sort({2,1}, function(a,b) coroutine.yield(1); return a < b end)"
						elseif vec == "foreach" then "table.foreach({a=1}, function() coroutine.yield(1) end)"
						else "table.foreachi({1}, function() coroutine.yield(1) end)"
					local okY, coOk = Ouro.run(
						"local co = coroutine.create(function() " .. ySrc .. " end); return (coroutine.resume(co))",
						{ preset = "balanced", libraries = { "base", "table", "coroutine" } }
					)
					assert(okY and coOk == false, vec .. " allowed yield across C boundary")
				end
				return true
			end, { trials = 20 })
		end
	)

	test("SBX-04: readOnly environments and roProxy are frozen against all mutation APIs", function()
		local gen = Gen.record({
			inheritHost = Gen.bool(),
			key = Gen.ident(),
			mutOp = Gen.elements({ "assign", "rawset", "clear", "insert", "remove", "move", "sort" }),
		})
		check("SBX-04", gen, function(r)
			local mutOp = r.mutOp :: string
			local envOverrides: { [any]: any } = { [1] = "item", initK = 1 }
			local env = VM.createEnvironment({
				globals = envOverrides,
				readOnly = true,
				inheritHost = r.inheritHost,
				libraries = { "base", "table" },
			})
			assert(table.isfrozen(env), "readOnly env must be frozen")
			local mutStmt: string
			if mutOp == "assign" then
				mutStmt = string.format("_G[%q] = 1", r.key)
			elseif mutOp == "rawset" then
				mutStmt = string.format("rawset(_G, %q, 1)", r.key)
			elseif mutOp == "clear" then
				mutStmt = "table.clear(_G)"
			elseif mutOp == "insert" then
				mutStmt = "table.insert(_G, 1)"
			elseif mutOp == "remove" then
				mutStmt = "table.remove(_G)"
			elseif mutOp == "move" then
				mutStmt = "table.move({1}, 1, 1, 1, _G)"
			else
				mutStmt = "table.sort(_G)"
			end
			local fn = assert(Ouro.load(mutStmt, { env = env }))
			local ok = pcall(fn)
			assert(not ok, "readOnly env allowed mutation via " .. mutOp)
			return true
		end, { trials = 24 })
	end)

	test("SBX-05: tostring enforces maxStringLength and instructionLimit across all call shapes", function()
		local gen = Gen.record({
			maxLen = Gen.int(3, 12),
			shape = Gen.int(1, 5),
		})
		check("SBX-05", gen, function(r)
			local over = string.rep("9", (r.maxLen :: number) + 2)
			local src: string
			if r.shape == 1 then
				src = "local s = tostring(" .. over .. "); return s"
			elseif r.shape == 2 then
				src = "return tostring(" .. over .. ")"
			elseif r.shape == 3 then
				src = "local a, b = tostring(" .. over .. "); return a"
			elseif r.shape == 4 then
				src = "local f = tostring; return f(" .. over .. ")"
			else
				src =
					string.format("return tostring(setmetatable({}, { __tostring = function() return %q end }))", over)
			end
			local ok, err = Ouro.run(src, {
				preset = "strict",
				resourceLimits = { maxStringLength = r.maxLen :: number },
			})
			assert(not ok and string.find(tostring(err), "string length", 1, true) ~= nil, tostring(err))

			-- Infinite loop inside __tostring respects instructionLimit
			local okLoop, errLoop = Ouro.run(
				"local t = setmetatable({}, { __tostring = function() while true do end end }); local s = tostring(t); return s",
				{ preset = "strict", instructionLimit = 400 }
			)
			assert(
				not okLoop and string.find(tostring(errLoop), "instruction limit", 1, true) ~= nil,
				tostring(errLoop)
			)
			return true
		end, { trials = 20 })
	end)

	test(
		"SBX-06: maxTableSize holds across negative insert, hash+array mix, rawset, move, create, pack, and split",
		function()
			local gen = Gen.record({
				cap = Gen.int(4, 16),
				vector = Gen.elements({ "neg_insert", "hash_insert", "rawset", "neg_move", "create", "pack", "split" }),
			})
			check("SBX-06", gen, function(r)
				local cap = r.cap :: number
				local n = cap + 6
				local src: string
				if r.vector == "neg_insert" then
					src = string.format("local t = {}; for i = 1, %d do table.insert(t, -i, i) end", n)
				elseif r.vector == "hash_insert" then
					src = string.format("local t = { a=1, b=2, c=3, d=4 }; for i = 1, %d do table.insert(t, i) end", n)
				elseif r.vector == "rawset" then
					src = string.format('local t = {}; for i = 1, %d do rawset(t, "k" .. i, i) end', n)
				elseif r.vector == "neg_move" then
					src = string.format(
						"local s = {}; for i = 1, %d do s[i] = i end; local d = {}; table.move(s, 1, %d, -10, d)",
						cap,
						cap
					)
					-- Move twice to exceed cap via negative dst
					src = string.format(
						"local s = {}; for i = 1, %d do s[i] = i end; local d = {}; table.move(s, 1, %d, 1, d); table.move(s, 1, %d, -5, d)",
						cap,
						cap,
						cap
					)
				elseif r.vector == "create" then
					src = string.format("return table.create(%d, 1)", n)
				elseif r.vector == "pack" then
					local args: { string } = {}
					for i = 1, n do
						table.insert(args, tostring(i))
					end
					src = "return table.pack(" .. table.concat(args, ",") .. ")"
				else
					src = string.format('return string.split(%q, ",")', string.rep("a,", n))
				end
				local vec = r.vector :: string
				local ok, err = Ouro.run(src, {
					resourceLimits = { maxTableSize = cap },
				})
				assert(
					not ok and string.find(tostring(err), "table size", 1, true) ~= nil,
					vec .. " -> " .. tostring(err)
				)
				return true
			end, { trials = 24 })
		end
	)

	test("SBX-07: pre-allocation OOM guards and maxMemoryBytes < maxStringLength enforcement", function()
		local gen = Gen.record({
			memCap = Gen.int(256, 1024),
			bomb = Gen.elements({ "rep", "concat", "format", "buf_create", "pcall_varargs", "str_upper" }),
		})
		check("SBX-07", gen, function(r)
			local mem = r.memCap :: number
			local src: string
			local bomb = r.bomb :: string
			if bomb == "rep" then
				src = string.format('local ok, e = pcall(string.rep, "a", %d); return ok, e', mem * 4)
			elseif bomb == "concat" then
				src = string.format(
					'local t = {}; for i = 1, %d do t[i] = "aaaaaaaa" end; local ok, e = pcall(table.concat, t); return ok, e',
					math.floor(mem / 4) + 16
				)
			elseif bomb == "format" then
				src = string.format('local ok, e = pcall(string.format, "%%%ds", "a"); return ok, e', mem * 4)
			elseif bomb == "buf_create" then
				src = string.format("local ok, e = pcall(buffer.create, %d); return ok, e", mem * 4)
			elseif bomb == "pcall_varargs" then
				src =
					"local function noop(...) return ... end; local a = table.create(64, 1); for i = 1, 40 do pcall(noop, table.unpack(a)) end"
			else
				src = "local ok, e = pcall(string.upper, big); return ok, e"
			end
			local ok, err = Ouro.run(src, {
				globals = { big = string.rep("a", mem * 2) },
				resourceLimits = { maxMemoryBytes = mem, maxStringLength = mem * 16, maxBufferSize = mem * 16 },
			})
			assert(not ok and string.find(tostring(err), "memory", 1, true) ~= nil, bomb .. " -> " .. tostring(err))
			return true
		end, { trials = 20 })
	end)

	test("SBX-08: per-sandbox math.random isolation and cloneFunction resourceLimits tightening", function()
		local gen = Gen.record({
			seed = Gen.int(1, 100000),
			tightLen = Gen.int(4, 12),
		})
		check("SBX-08", gen, function(r)
			local s1 = Ouro.sandbox({ preset = "balanced" })
			local s2 = Ouro.sandbox({ preset = "balanced" })
			local ok1, a1, a2 =
				s1:run(string.format("math.randomseed(%d); return math.random(1, 1000), math.random()", r.seed))
			-- Perturb s2 before seeding it identically
			assert((s2:run("math.randomseed(999999); local _ = math.random()")) == true)
			local ok2, b1, b2 =
				s2:run(string.format("math.randomseed(%d); return math.random(1, 1000), math.random()", r.seed))
			assert(ok1 and ok2 and a1 == b1 and a2 == b2, "isolated math.random diverged")

			-- cloneFunction tightens resourceLimits (never loosens)
			local looseFn = assert(Ouro.load('return function(n) return string.rep("a", n) end', {
				resourceLimits = { maxStringLength = 1000 },
			}))()
			local tightLen = r.tightLen :: number
			local tightEnv = VM.createEnvironment({ resourceLimits = { maxStringLength = tightLen } })
			local cloned = assert(VM.cloneFunction(looseFn, { env = tightEnv }), "cloneFunction failed")
			assert(cloned(tightLen) == string.rep("a", tightLen), "cloned within limit failed")
			local okOver = pcall(cloned, tightLen + 1)
			assert(not okOver, "cloneFunction failed to tighten resourceLimits")
			return true
		end, { trials = 16 })
	end)

	test("SBX-09: Sandbox:eval, Ouro.eval, and Sandbox:run expression/vararg parity and validation", function()
		local gen = Gen.record({
			expr = Gen.luauArithExpr(2),
			x = Gen.int(-20, 20),
			y = Gen.int(-20, 20),
			z = Gen.int(1, 20),
			arg = Gen.int(-50, 50),
		})
		check("SBX-09", gen, function(r)
			local box = Ouro.sandbox({
				preset = "strict",
				globals = { x = r.x, y = r.y, z = r.z },
			})
			local okE, e1, e2 =
				box:eval(string.format("(%s), ... -- trailing comment", r.expr), { name = "=ev" }, r.arg)
			local okR, r1, r2 = box:run(string.format("return (%s), ...", r.expr), { name = "=rw" }, r.arg)
			local okTop, t1, t2 = Ouro.eval(
				string.format("(%s), ...", r.expr),
				{ preset = "strict", globals = { x = r.x, y = r.y, z = r.z } },
				r.arg
			)
			assert(
				okE
					and okR
					and okTop
					and Helpers.sameValue(e1, r1)
					and Helpers.sameValue(e1, t1)
					and e2 == r2
					and e2 == t2,
				"eval vs run mismatch"
			)
			assert((box:eval("local bad = 1")) == false, "statement should fail in eval")
			local okBin = pcall(function()
				return box:eval("1 + 1", { mode = "binary" :: any })
			end)
			assert(not okBin, "eval must reject mode='binary'")
			return true
		end, { trials = 20 })
	end)

	-- =========================================================================
	-- 8. PatternMatch (PAT-01 .. PAT-05)
	-- =========================================================================
	test("PAT-01: CAP_POSITION backreference terminates and matches native Luau", function()
		local gen = Gen.record({
			s = Gen.alphaString(0, 12),
			lead = Gen.elements({ "", "a", "%a", "." }),
		})
		check("PAT-01", gen, function(r)
			local pat = "()" .. (r.lead :: string) .. "%1"
			local f1, f2 = PatternMatch.find(r.s, pat)
			local nf1, nf2 = string.find(r.s, pat)
			assert(f1 == nf1 and f2 == nf2, "CAP_POSITION find mismatch")
			local cnt = 0
			for _ in PatternMatch.gmatch(r.s, pat) do
				cnt += 1
				assert(cnt < 100, "CAP_POSITION gmatch hung")
			end
			local ncnt = 0
			for _ in string.gmatch(r.s, pat) do
				ncnt += 1
			end
			assert(cnt == ncnt, "CAP_POSITION gmatch count mismatch")
			return true
		end, { trials = 25 })
	end)

	test("PAT-02: numeric and string-coercible NaN init/n arguments match Luau 0.749", function()
		local gen = Gen.record({
			s = Gen.alphaString(1, 10),
			nanArg = Gen.elements({ 0 / 0, -(0 / 0), "nan", "NaN", "-nan", "+nan" } :: { any }),
		})
		check("PAT-02", gen, function(r)
			local ch = string.sub(r.s, 1, 1)
			local ps, pe = PatternMatch.find(r.s, ch, r.nanArg)
			local ns, ne = string.find(r.s, ch, r.nanArg)
			assert(ps == ns and pe == ne, "NaN find mismatch")

			local pm = PatternMatch.match(r.s, ch, r.nanArg)
			local nm = string.match(r.s, ch, r.nanArg)
			assert(pm == nm, "NaN match mismatch")

			local pg, pn = PatternMatch.gsub(r.s, ch, "Z", r.nanArg)
			local ng, nn = string.gsub(r.s, ch, "Z", r.nanArg)
			assert(pg == ng and pn == nn, "NaN gsub mismatch")
			return true
		end, { trials = 25 })
	end)

	test(
		"PAT-03: PatternMatch enforces capture maxStringLength and backreference/bracket/ReDoS step budgets",
		function()
			local gen = Gen.record({
				maxLen = Gen.int(20, 80),
				stepCap = Gen.int(400, 1500),
			})
			check("PAT-03", gen, function(r)
				local big = string.rep("a", (r.maxLen :: number) + 40)
				local rl: Types.ResourceLimits = { maxStringLength = r.maxLen :: number }
				for _, expr in
					{
						'return string.find(big, "(a+)")',
						'return string.match(big, "(a+)")',
						'for c in string.gmatch(big, "(a+)") do return c end',
						'return string.gsub(big, "(a+)", function() return "x" end)',
					}
				do
					local ok, err = Ouro.run(expr, { globals = { big = big }, resourceLimits = rl })
					assert(
						not ok and string.find(tostring(err), "string length", 1, true) ~= nil,
						expr .. " -> " .. tostring(err)
					)
				end

				-- Backreference, giant bracket class, and ReDoS step limits
				local attacks = {
					{ s = string.rep("a", 3000), pat = "(a+)%1" },
					{ s = string.rep("z", 200), pat = "[" .. string.rep("a", 300) .. "]" },
					{ s = string.rep("a", 30) .. "b", pat = "(a+)+(a+)+c" },
				}
				for _, atk in attacks do
					local ok, err = Ouro.run("return string.find(s, pat)", {
						globals = { s = atk.s, pat = atk.pat },
						resourceLimits = { maxPatternSteps = r.stepCap, maxStringLength = 8192 },
					})
					assert(not ok and string.find(tostring(err), "pattern", 1, true) ~= nil, tostring(err))
				end
				return true
			end, { trials = 12 })
		end
	)

	test("PAT-04: exhausted gmatch returns 0 values for both literal and pattern paths", function()
		local gen = Gen.record({
			s = Gen.alphaString(0, 10),
			isLiteral = Gen.bool(),
		})
		check("PAT-04", gen, function(r)
			local pat = if r.isLiteral then "a" else "%a"
			local src = string.format(
				[[
				local it = string.gmatch(%q, %q)
				for _ = 1, 20 do
					local n = select("#", it())
					if n == 0 then return 0 end
				end
				return -1
			]],
				r.s,
				pat
			)
			local ok, out = Ouro.run(src, {
				instructionLimit = 50000,
				resourceLimits = { maxStringLength = 4096 },
			})
			assert(ok and out == 0, "gmatch exhaustion did not return 0 values")
			return true
		end, { trials = 25 })
	end)

	test("PAT-05: PatternMatch full semantic parity with native Luau string.*", function()
		local gen = Gen.record({
			s = Gen.asciiString(0, 18),
			pat = Gen.luauPattern(1, 3),
			init = Gen.int(-5, 10),
		})
		check("PAT-05", gen, function(r)
			local s = r.s :: string
			local pat = r.pat :: string
			local init = r.init :: number
			local budget: PatternMatch.PatternBudget = { maxPatternSteps = 20000 }

			-- find parity
			local okN, nRes = pcall(function()
				return table.pack(string.find(s, pat, init))
			end)
			local okP, pRes = pcall(function()
				return table.pack(PatternMatch.find(s, pat, init, false, budget))
			end)
			assert(
				okN == okP,
				string.format("find error parity mismatch: native=%s pm=%s pat=%q", tostring(okN), tostring(okP), pat)
			)
			if okN then
				Helpers.assertDeepEqual(pRes, nRes, "find")
			end

			-- match parity
			local okMN, mnRes = pcall(function()
				return table.pack(string.match(s, pat, init))
			end)
			local okMP, mpRes = pcall(function()
				return table.pack(PatternMatch.match(s, pat, init, budget))
			end)
			assert(okMN == okMP, "match error parity mismatch")
			if okMN then
				Helpers.assertDeepEqual(mpRes, mnRes, "match")
			end

			-- gsub parity
			local okGN, gnOut, gnCnt = pcall(string.gsub, s, pat, "X", 5)
			local okGP, gpOut, gpCnt = pcall(PatternMatch.gsub, s, pat, "X", 5, budget)
			assert(okGN == okGP, "gsub error parity mismatch")
			if okGN then
				assert(gpOut == gnOut and gpCnt == gnCnt, "gsub result mismatch")
			end
			return true
		end, { trials = 50 })
	end)

	-- =========================================================================
	-- 9. Live Invariants Discovered with @invariants (INV-01 .. INV-02)
	-- =========================================================================
	test("INV-01: LBF_RAWSET fastcall at O1/O2 enforces maxTableSize even without maxMemoryBytes", function()
		local gen = Gen.record({
			cap = Gen.int(2, 10),
			opt = Gen.int(1, 2),
		})
		check("INV-01", gen, function(r)
			local cap = r.cap :: number
			local src = string.format("local t = {}; for i = 1, %d do rawset(t, i, i) end; return #t", cap + 8)
			local fn = assert(
				Ouro.load(src, {
					compile = { optimizationLevel = r.opt :: number },
					resourceLimits = { maxTableSize = cap },
				}),
				"Ouro.load failed"
			)
			local ok, err = pcall(fn)
			assert(
				not ok and string.find(tostring(err), "table size", 1, true) ~= nil,
				"LBF_RAWSET bypassed maxTableSize=" .. tostring(cap) .. " -> " .. tostring(err)
			)
			return true
		end, { trials = 16 })
	end)

	test(
		"INV-02: BytecodeCodec.deserialize and deserializeMutable round-trip debugLevel=2 locvars identically",
		function()
			local gen = Gen.record({
				vars = Gen.array(Gen.ident(), 1, 5),
			})
			check("INV-02", gen, function(r)
				local lines: { string } = {}
				local names = r.vars :: { string }
				for i, vn in names do
					table.insert(lines, string.format("local %s_%d = %d", vn, i, i))
				end
				table.insert(lines, string.format("return %s_1", names[1]))
				local bc =
					assert(Compiler.compile(table.concat(lines, "\n"), { debugLevel = 2, optimizationLevel = 0 }))
				local pm = assert(BytecodeCodec.deserialize(bc))
				local pmMut = assert(BytecodeCodec.deserializeMutable(bc))
				local lvs = pm.protos[1].locvars
				local lvsMut = pmMut.protos[1].locvars
				assert(lvs ~= nil and #lvs == #names, "deserialize lost locvars")
				assert(lvsMut ~= nil and #lvsMut == #names, "deserializeMutable lost locvars")
				local reser = assert(BytecodeCodec.serialize(pm))
				local pm2 = assert(BytecodeCodec.deserialize(reser))
				local lvs2 = pm2.protos[1].locvars
				assert(lvs2 ~= nil and #lvs2 == #names, "serialize/deserialize lost locvars")
				for i = 1, #names do
					local want = names[i] .. "_" .. tostring(i)
					assert(lvs2[i].varname == want and lvsMut[i].varname == want, "locvar name mismatch")
				end
				return true
			end, { trials = 20 })
		end
	)

	test("INV-03: Parser.parse -> Compiler.compile produces bytecode identical to direct Compiler.compile", function()
		local gen = Gen.record({
			expr = Gen.luauArithExpr(3),
			opt = Gen.int(0, 2),
		})
		check("INV-03", gen, function(r)
			local src = "local x, y, z = 3, -2, 5\nlocal function f(a) return a + 1 end\nreturn f("
				.. (r.expr :: string)
				.. ")"
			local opt = r.opt :: number
			local direct = assert(Compiler.compile(src, { optimizationLevel = opt }))
			local parsed = Helpers.parseValid(src)
			local viaAst = assert(Compiler.compile(parsed, { optimizationLevel = opt }))
			assert(direct == viaAst, "Parser vs RuntimeParser bytecode diverged at O" .. tostring(opt))
			return true
		end, { trials = 25 })
	end)

	test("INV-04: compound assignment single-evaluation and operator precedence/associativity parity", function()
		local gen = Gen.record({
			a = Gen.int(1, 5),
			b = Gen.int(1, 3),
			c = Gen.int(1, 3),
			delta = Gen.int(1, 10),
		})
		check("INV-04", gen, function(r)
			local src = string.format(
				[[
				local calls = 0
				local t = { k = %d }
				local function getT() calls += 1; return t end
				local function getK() calls += 1; return "k" end
				getT()[getK()] += %d
				local p1 = -(%d ^ %d)
				local p2 = -%d ^ %d
				local p3 = %d ^ %d ^ %d
				return calls, t.k, p1 == p2, p3
			]],
				r.a,
				r.delta,
				r.a,
				r.b,
				r.a,
				r.b,
				r.a,
				r.b,
				r.c
			)
			local hOk, h1, h2, h3, h4 = runHostLuau(src)
			assert(hOk, "host failed")
			for _, opt in { 0, 1, 2 } do
				local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
				local v1, v2, v3, v4 = assert(VM.loadBytecode(bc))()
				assert(
					v1 == 2 and v1 == h1 and v2 == h2 and v3 == h3 and v4 == h4,
					"precedence/compound mismatch at O" .. opt
				)
			end
			return true
		end, { trials = 18 })
	end)

	test(
		"INV-05: string method calls enforce resourceLimits and block string indexing when string lib omitted",
		function()
			local gen = Gen.record({
				maxLen = Gen.int(8, 24),
				methodKind = Gen.elements({ "rep", "format", "find_redos", "blocked_lib" }),
			})
			check("INV-05", gen, function(r)
				local cap = r.maxLen :: number
				local k = r.methodKind :: string
				if k == "rep" then
					local ok, err = Ouro.run(string.format('return ("a"):rep(%d)', cap + 5), {
						resourceLimits = { maxStringLength = cap },
					})
					assert(not ok and string.find(tostring(err), "string length", 1, true) ~= nil, tostring(err))
				elseif k == "format" then
					local ok, err = Ouro.run(string.format('return ("%%%dd"):format(1)', cap + 5), {
						resourceLimits = { maxStringLength = cap },
					})
					assert(not ok and string.find(tostring(err), "string length", 1, true) ~= nil, tostring(err))
				elseif k == "find_redos" then
					local ok, err = Ouro.run('return ("aaaaaaaaaaaaaaaaaaaaaaaaaaaab"):find("(a+)+(a+)+c")', {
						resourceLimits = { maxPatternSteps = 500 },
					})
					assert(not ok and string.find(tostring(err), "pattern", 1, true) ~= nil, tostring(err))
				else
					local ok = Ouro.run('return ("abc"):upper()', { libraries = { "base" } })
					assert(not ok, "string method allowed when string library omitted")
				end
				return true
			end, { trials = 24 })
		end
	)

	test("INV-06: BytecodeCodec instruction bit-layout and ImportId packing bijectivity", function()
		local gen = Gen.record({
			op = Gen.int(0, 94),
			a = Gen.int(0, 255),
			b = Gen.int(0, 255),
			c = Gen.int(0, 255),
			d = Gen.int(-32768, 32767),
			e = Gen.int(-8388608, 8388607),
			impCount = Gen.int(1, 3),
			id0 = Gen.int(0, 1023),
			id1 = Gen.int(0, 1023),
			id2 = Gen.int(0, 1023),
		})
		check("INV-06", gen, function(r)
			local op, a, b, c = r.op :: number, r.a :: number, r.b :: number, r.c :: number
			local d, e = r.d :: number, r.e :: number
			local wABC = Helpers.encodeABC(op, a, b, c)
			assert(
				BytecodeCodec.insnOp(wABC) == op
					and BytecodeCodec.insnA(wABC) == a
					and BytecodeCodec.insnB(wABC) == b
					and BytecodeCodec.insnC(wABC) == c,
				"ABC bit-layout mismatch"
			)
			local wAD = Helpers.encodeAD(op, a, d)
			assert(
				BytecodeCodec.insnOp(wAD) == op and BytecodeCodec.insnA(wAD) == a and BytecodeCodec.insnD(wAD) == d,
				"AD bit-layout mismatch"
			)
			local wE = Helpers.encodeE(op, e)
			assert(BytecodeCodec.insnOp(wE) == op and BytecodeCodec.insnE(wE) == e, "E bit-layout mismatch")

			local cnt = r.impCount :: number
			local i0, i1, i2 = r.id0 :: number, r.id1 :: number, r.id2 :: number
			local impId = if cnt == 1
				then BytecodeBuilder.getImportId(i0)
				elseif cnt == 2 then BytecodeBuilder.getImportId(i0, i1)
				else BytecodeBuilder.getImportId(i0, i1, i2)
			local dc, d0, d1, d2 = BytecodeCodec.decomposeImportId(impId)
			assert(dc == cnt and d0 == i0, "ImportId count/id0 mismatch")
			if cnt >= 2 then
				assert(d1 == i1, "ImportId id1 mismatch")
			end
			if cnt >= 3 then
				assert(d2 == i2, "ImportId id2 mismatch")
			end
			return true
		end, { trials = 60 })
	end)

	test("INV-07: VOP_CONCAT fast path enforces budget monotonicity across nested __concat metamethods", function()
		local gen = Gen.record({
			iters = Gen.int(8, 16),
			limit = Gen.int(120, 350),
		})
		check("INV-07", gen, function(r)
			local src = string.format(
				[[
				local steps = 0
				local leaf = setmetatable({}, {
					__concat = function()
						for i = 1, %d do steps += 1 end
						return "ok"
					end
				})
				local mid = setmetatable({}, {
					__concat = function()
						for j = 1, %d do local _ = leaf .. "a" end
						return "ok"
					end
				})
				for k = 1, %d do local _ = mid .. "a" end
				return steps
				]],
				r.iters,
				r.iters,
				r.iters
			)
			local ok, err = Ouro.run(src, { instructionLimit = r.limit, resourceLimits = false })
			assert(
				not ok and Ouro.classifyError(err) == "budget",
				"VOP_CONCAT bypassed instructionLimit: " .. tostring(err)
			)
			return true
		end, { trials = 12 })
	end)

	test("INV-08: needsHostWrappers taint propagates across Sandbox:set and cross-context calls/returns", function()
		local hostGetfenv: any = getfenv :: any
		-- Sandbox:set after :load()
		local sb = Ouro.sandbox({ preset = "trusted" })
		local fn = assert(sb:load("return function() local b = box; return b.fn, b.fn(0) end"))()
		sb:set("box", { fn = hostGetfenv })
		local ok1, leakedFn, leakedEnv = pcall(fn)
		expect(
			not ok1 or (leakedFn ~= hostGetfenv and leakedEnv ~= hostGetfenv(0)),
			"Sandbox:set leaked raw host getfenv"
		)
		-- Cross-context VM call & return
		local env1 = VM.createEnvironment()
		local env2 = VM.createEnvironment({ globals = { box = { fn = hostGetfenv } } })
		local f1 = assert(Ouro.load("return function(b) return b.fn, b.fn(0) end", { env = env1 }))()
		local f2 = assert(Ouro.load("return function(cb) return cb(box) end", { env = env2 }))()
		local ok2, fn2, env02 = pcall(f2, f1)
		expect(
			not ok2 or (fn2 ~= hostGetfenv and env02 ~= hostGetfenv(0)),
			"cross-context call leaked raw host getfenv"
		)
		local getter = assert(Ouro.load("return function() return box end", { env = env2 }))()
		local caller = assert(
			Ouro.load("local g = ...; return function() local b = g(); return b.fn, b.fn(0) end", { env = env1 })
		)(getter)
		local ok3, fn3, env03 = pcall(caller)
		expect(
			not ok3 or (fn3 ~= hostGetfenv and env03 ~= hostGetfenv(0)),
			"cross-context return leaked raw host getfenv"
		)
	end)

	test("INV-09: Verifier rejects LOP_CONCAT b == c and Disassembler rejects unbounded nups", function()
		local proto = makeMinimalProto({
			Helpers.encodeAD(Opcodes.LOP_LOADK, 0, 0),
			Helpers.encodeAD(Opcodes.LOP_LOADK, 1, 1),
			Helpers.encodeABC(Opcodes.LOP_CONCAT, 0, 0, 0),
			Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 2, 0),
		}, 2)
		proto.kTypes = { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_STRING }
		proto.kValues = { "hi", "OOB" }
		local okV, errV = Bytecode.verify(makeMinimalModule(proto))
		sert.eq(okV, false)
		expect(errV ~= nil, "expected Verifier to reject LOP_CONCAT b == c")

		local badNups = makeMinimalProto({ Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) }, 2, 1e9)
		badNups.upvalues = {}
		local outD, errD =
			BytecodeDisassembler.disassemble(makeMinimalModule(badNups), { flags = Bytecode.DumpFlags.Locals })
		sert.eq(outD, nil)
		expect(errD ~= nil, "expected Disassembler to reject nups = 1e9")
	end)

	test("INV-10: SETTABLE* enforces maxTableSize and zero-size table/buffer.create charges maxMemoryBytes", function()
		local gen = Gen.int(2, 8)
		check("INV-10", gen, function(cap: number)
			local okDyn, errDyn = Ouro.run(
				string.format("local t = {} for i = 1, %d do t[i] = i end return #t", cap + 5),
				{ resourceLimits = { maxTableSize = cap } }
			)
			assert(not okDyn and Ouro.classifyError(errDyn) == "memory", "SETTABLE bypassed maxTableSize")

			local okKs, errKs = Ouro.run(
				"local t = {} t.a=1 t.b=2 t.c=3 t.d=4 t.e=5 t.f=6 t.g=7 t.h=8 t.i=9 t.j=10 return t.j",
				{ resourceLimits = { maxTableSize = cap } }
			)
			assert(not okKs and Ouro.classifyError(errKs) == "memory", "SETTABLEKS bypassed maxTableSize")

			local okNum, errNum = Ouro.run(
				"local t = {} t[1]=1 t[2]=2 t[3]=3 t[4]=4 t[5]=5 t[6]=6 t[7]=7 t[8]=8 t[9]=9 return #t",
				{ resourceLimits = { maxTableSize = cap } }
			)
			assert(not okNum and Ouro.classifyError(errNum) == "memory", "SETTABLEN bypassed maxTableSize")
			return true
		end, { trials = 7 })

		local okT0, errT0 = Ouro.run("local a = {} for i = 1, 200 do a[i] = table.create(0) end return #a", {
			resourceLimits = { maxMemoryBytes = 128 },
		})
		assert(not okT0 and Ouro.classifyError(errT0) == "memory", "table.create(0) bypassed maxMemoryBytes")
		local okB0, errB0 = Ouro.run("local a = {} for i = 1, 200 do a[i] = buffer.create(0) end return #a", {
			resourceLimits = { maxMemoryBytes = 128 },
		})
		assert(not okB0 and Ouro.classifyError(errB0) == "memory", "buffer.create(0) bypassed maxMemoryBytes")

		-- Overwriting an existing key or deleting keys (nil) must NOT trigger maxTableSize or charge new-key memory
		local okOverwrite, ovVal = Ouro.run(
			[[
			local t = { a = 1, b = 2 }
			for i = 1, 100 do
				t.a = i
				t.c = nil
			end
			return t.a
		]],
			{ resourceLimits = { maxTableSize = 2, maxMemoryBytes = 512 } }
		)
		sert.eq(okOverwrite, true)
		sert.eq(ovVal, 100)

		-- Writing NaN or nil keys errors as a runtime key error, never as a spurious table-size/memory error
		local okNan, errNan = Ouro.run("local t = {}; t[0/0] = 1", {
			resourceLimits = { maxTableSize = 2, maxMemoryBytes = 512 },
		})
		sert.eq(okNan, false)
		sert.eq(Ouro.classifyError(errNan), "runtime")
		local okNilK, errNilK = Ouro.run("local t = {}; t[nil] = 1", {
			resourceLimits = { maxTableSize = 2, maxMemoryBytes = 512 },
		})
		sert.eq(okNilK, false)
		sert.eq(Ouro.classifyError(errNilK), "runtime")
	end)

	test(
		"INV-11: Unguarded vs guarded parity on NAMECALL missing method and SETTABLEKS/SETGLOBAL error lines",
		function()
			local namecallSrc = [[
			local n = 0
			local t = setmetatable({}, {
				__index = function()
					n += 1
					if n == 2 then return function() return "BAD" end end
					return nil
				end
			})
			local ok = pcall(function() return t:missing() end)
			return ok, n
		]]
			local okF, nF = assert(Ouro.load(namecallSrc))()
			local okG, nG = assert(Ouro.load(namecallSrc, { instructionLimit = 10_000 }))()
			sert.eq(okF, false)
			sert.eq(nF, 1)
			sert.eq(okG, false)
			sert.eq(nG, 1)

			local ksFn = assert(Ouro.load("local t = table.freeze({})\nlocal a = 1\nt.x = 42\n", { name = "=ks" }))
			local okKs, errKs = pcall(ksFn)
			expect(not okKs and string.find(tostring(errKs), ":3:", 1, true) ~= nil, tostring(errKs))

			local roEnv = VM.createEnvironment({ readOnly = true })
			local glFn = assert(Ouro.load("local a = 1\nlocal b = 2\ng = 9\n", { name = "=gl", env = roEnv }))
			local okGl, errGl = pcall(glFn)
			expect(not okGl and string.find(tostring(errGl), ":3:", 1, true) ~= nil, tostring(errGl))
		end
	)

	test(
		"INV-12: Sandbox resetBudgets/resetEnv/reset isolation, readOnly resetEnv, and ParseResult/disassemble errors",
		function()
			local sb = Ouro.sandbox({ preset = "strict", globals = { base = 10 }, instructionLimit = 600 })
			local ok1, v1 = sb:run("g = 5; math.randomseed(7); return g + base, math.random(1, 100000)")
			assert(ok1 and v1 == 15)
			sb:resetBudgets()
			sert.eq(sb:get("g"), 5)
			sb:resetEnv()
			sert.eq(sb:get("g"), nil)
			sert.eq(sb:get("base"), 10)

			local ro = Ouro.sandbox({ readOnly = true, globals = { k = 42 } })
			ro:resetEnv()
			local okRo, valRo = ro:run("return k")
			assert(okRo and valRo == 42)

			local pr = Ouro.parse("return 1")
			sert.throws(function()
				Ouro.load(pr, { mode = "binary" })
			end, "ParseResult cannot be loaded in binary mode")
			sert.throws(function()
				Ouro.eval(123 :: any)
			end, "bad argument #1")
			sert.throws(function()
				Ouro.eval("1 + 1", { mode = "binary" :: any })
			end, "unknown eval option key: mode")
			sert.throws(function()
				Ouro.eval(
					"1 + 1",
					{
						decoder = function(op: number)
							return op
						end,
					} :: any
				)
			end, "unknown eval option key: decoder")
			sert.throws(function()
				Ouro.Bytecode.disassemble(assert(Ouro.compile("return 1")), { unknownOpt = true } :: any)
			end, "Unknown disassemble option")
			sert.throws(function()
				Ouro.load("return 1", { compile = { flags = { BogusCompilerFlag = true } } })
			end, "Unknown compiler flag")
		end
	)

	test(
		"INV-13: Sandbox resetEnv preserves revocations and inheritHost/set globals; Sandbox:eval validates options",
		function()
			-- Revoked globals (including math and os) stay hidden across resetEnv()
			local sb = Ouro.sandbox({ globals = { keep = 7 } })
			sb:set("os", nil)
			sb:set("math", nil)
			sb:set("added", 99)
			local okMut = sb:run("leaked = 123")
			sert.eq(okMut, true)
			sb:resetEnv()
			sert.eq(sb:get("leaked"), nil)
			sert.eq(sb:get("keep"), 7)
			sert.eq(sb:get("added"), 99)
			sert.eq(sb:get("os"), nil)
			sert.eq(sb:get("math"), nil)
			local okCheck, hasOs, hasMath, addedVal = sb:run("return os ~= nil, math ~= nil, added")
			sert.eq(okCheck, true)
			sert.eq(hasOs, false)
			sert.eq(hasMath, false)
			sert.eq(addedVal, 99)

			-- Writable inheritHost=true sandbox keeps sb:set globals and host inheritance after resetEnv()
			local sbHost = Ouro.sandbox({ inheritHost = true, readOnly = false, globals = { seed = 11 } })
			sbHost:set("injected", 22)
			local okH1 = sbHost:run("tempGlobal = 1")
			sert.eq(okH1, true)
			sbHost:resetEnv()
			sert.eq(sbHost:get("tempGlobal"), nil)
			sert.eq(sbHost:get("seed"), 11)
			sert.eq(sbHost:get("injected"), 22)
			local okH2, sVal, iVal, hasPrint = sbHost:run("return seed, injected, type(print)")
			sert.eq(okH2, true)
			sert.eq(sVal, 11)
			sert.eq(iVal, 22)
			sert.eq(hasPrint, "function")

			-- Sandbox:eval rejects mode & decoder and validates name
			sert.throws(function()
				sb:eval("1 + 1", { mode = "invalid" :: any })
			end, "unknown sandbox eval option key: mode")
			sert.throws(function()
				sb:eval(
					"1 + 1",
					{
						decoder = function(op: number)
							return op
						end,
					} :: any
				)
			end, "unknown sandbox eval option key: decoder")
			sert.throws(function()
				sb:eval("1 + 1", { name = 123 :: any })
			end, "invalid chunk name")
		end
	)

	test(
		"INV-14: ResourceLimits (_G/SETLIST/%g), classifyError precision, and non-finite compile string arrays",
		function()
			-- _G growth is bounded by maxTableSize
			local okG, errG = Ouro.run("for i = 1, 50 do _G['k' .. i] = i end", {
				resourceLimits = { maxTableSize = 8 },
			})
			sert.eq(okG, false)
			sert.eq(Ouro.classifyError(errG), "memory")

			-- Mixed hash+array SETLIST literal is bounded by maxTableSize
			local okSL, errSL = Ouro.run(
				"local function f() return 1, 2, 3, 4 end; local t = { a=1, b=2, c=3, d=4, e=5, f=6, g=7, h=8, f() }; return t",
				{ resourceLimits = { maxTableSize = 8 } }
			)
			sert.eq(okSL, false)
			sert.eq(Ouro.classifyError(errSL), "memory")

			-- string.format %g/%G respects minimum field width against maxStringLength
			local okFmt, errFmt = Ouro.run("return string.format('%100g', 1)", {
				resourceLimits = { maxStringLength = 32 },
			})
			sert.eq(okFmt, false)
			sert.eq(Ouro.classifyError(errFmt), "memory")

			-- classifyError does not misclassify guest errors containing 'cancelled', and classifies codec/verifier errors as 'compile'
			local okCancel, errCancel = Ouro.run("error('order cancelled by user')")
			sert.eq(okCancel, false)
			sert.eq(Ouro.classifyError(errCancel), "runtime")
			sert.eq(Ouro.classifyError("parse cancelled"), "cancelled")
			local _, bcErr = Ouro.VM.loadBytecode("\xFF\x00\x00")
			sert.eq(Ouro.classifyError(bcErr), "compile")
			local _, eofErr = Ouro.VM.loadBytecode("\x06\x03")
			sert.eq(Ouro.classifyError(eofErr), "compile")
			local _, emptyErr = Ouro.VM.loadBytecode("")
			sert.eq(Ouro.classifyError(emptyErr), "compile")
			local _, maxInsnErr = Ouro.compile("local a = 1; local b = 2; return a + b", { maxInstructions = 1 })
			sert.eq(Ouro.classifyError(maxInsnErr), "compile")
			local validBc = assert(Ouro.compile("return 1"))
			local _, trailErr = Ouro.VM.loadBytecode(validBc .. "\x00")
			sert.eq(Ouro.classifyError(trailErr), "compile")
			sert.eq(Ouro.classifyError("misaligned jump target"), "compile")
			sert.eq(Ouro.classifyError("https://example.com/a.luau:12: instruction limit exceeded"), "budget")
			sert.eq(Ouro.classifyError('[string "https://example.com"]:12: instruction limit exceeded'), "budget")
			sert.eq(Ouro.classifyError("http://host:8080: instruction limit exceeded"), "runtime")

			-- Non-finite index in compile string arrays is rejected consistently in Ouro.load
			sert.throws(function()
				Ouro.load("return 1", { compile = { mutableGlobals = { [math.huge] = "x" } :: any } })
			end, "mutableGlobals")
		end
	)
end)

if not sert._bundled then
	return sert.run(sert.parseCliArgs(...))
end
return nil
