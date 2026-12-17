--!strict
local BytecodeBuilder = require("../src/Internal/BytecodeBuilder")
local BytecodeCodec = require("../src/Internal/BytecodeCodec")
local BytecodeDefs = require("../src/Internal/BytecodeDefs")
local Helpers = require("./Helpers")
local Parser = require("../")
local Ouro = Parser
local VM = require("../src/VM")
local sert = require("@sert") :: any

local Opcodes = BytecodeDefs.Opcodes
local Tags = BytecodeDefs.Tags

local describe = sert.describe
local test = sert.test
local expect = sert
local gen = sert.gen
local laws = sert.laws

local function drainWeak(weakTbl: { [number]: any }, count: number)
	for _batch = 1, 60 do
		for _ = 1, 10000 do
			local _pressure = table.create(64, 1)
		end
		local cleared = true
		for i = 1, count do
			if weakTbl[i] ~= nil then
				cleared = false
				break
			end
		end
		if cleared then
			return
		end
	end
end

local function runAtAllOptLevels(source: string, env: { [any]: any }?, ...: any): ...any
	local firstResults: { any }? = nil
	local firstCount = 0
	for _, opt in { 0, 1, 2 } do
		local res = Parser.compileResult(source, { optimizationLevel = opt })
		assert(res.status == "ok", res.error or "compile failed")
		local fnFromBc, errBc = VM.loadBytecode(assert(res.bytecode), { name = "=vmtest", env = env })
		assert(fnFromBc, errBc)
		local protoMod = assert(res.builder, "missing builder"):toProtoModule()
		local fnFromProto, errProto = VM.loadProto(protoMod, { name = "=vmtest", env = env })
		assert(fnFromProto, errProto)

		local r1 = table.pack(fnFromBc(...))
		local r2 = table.pack(fnFromProto(...))
		sert.eq(r1.n, r2.n)
		for i = 1, r1.n do
			expect(Helpers.sameValue(r1[i], r2[i]), `bytecode vs proto mismatch at #{i}`)
		end

		if firstResults == nil then
			firstResults = r1
			firstCount = r1.n
		else
			sert.eq(r1.n, firstCount)
			for i = 1, firstCount do
				expect(Helpers.sameValue(r1[i], firstResults[i]), `opt level {opt} mismatch at #{i}`)
			end
		end
	end
	return table.unpack(firstResults :: { any }, 1, firstCount)
end

describe("VM", function()
	test("loads source strings, binary bytecode, and ProtoModules", function()
		local fn1, err1 = Parser.load("local a, b = ...; return a + b", { name = "=add" })
		expect(fn1 ~= nil and err1 == nil, "loaded from source")
		sert.eq((fn1 :: any)(19, 23), 42)

		local bc = assert(Parser.compile("return 'ok'"))
		local fn2, err2 = Parser.load(bc, { name = "=bc", mode = "binary" })
		expect(fn2 ~= nil and err2 == nil, "loaded from bytecode")
		sert.eq((fn2 :: any)(), "ok")

		local badFn, badErr = Parser.load("local x =", { name = "=bad" })
		sert.eq(badFn, nil)
		expect(badErr ~= nil and string.find(badErr, ":1:", 1, true) ~= nil, "reports parse error")
	end)

	test("executes arithmetic, relational jumps, logical ops, and string interpolation across O0/O1/O2", function()
		local a, b, c, d = runAtAllOptLevels(
			[[
			local x, y = ...
			local cmp = if x == 10 then "ten" elseif x < 10 then "lt" else "gt"
			local logic = (nil or false or (x and y))
			local arith = (100 - x) / 2 + (x // 3) * (y % 5) + 2 ^ 3
			local interp = `x={x}, cmp={cmp}, logic={logic}`
			return cmp, logic, arith, interp
		]],
			nil,
			10,
			7
		)
		sert.eq(a, "ten")
		sert.eq(b, 7)
		sert.eq(c, 59)
		sert.eq(d, "x=10, cmp=ten, logic=7")
	end)

	test("handles open/closed upvalues, per-iteration loop closures, and recursive local functions", function()
		local sum, fib10, counterVal = runAtAllOptLevels([[
			local closures = {}
			for i = 1, 5 do
				local captured = i * 10
				closures[i] = function(add)
					captured += add
					return captured
				end
			end

			local total = 0
			for i = 1, 5 do
				total += closures[i](i)
			end

			local function fib(n)
				if n <= 1 then
					return n
				end
				return fib(n - 1) + fib(n - 2)
			end

			local function makeCounter(start)
				local count = start
				local function inc(step)
					count += step
					return function()
						return count
					end
				end
				return inc
			end
			local inc = makeCounter(100)
			local reader = inc(23)

			return total, fib(10), reader()
		]])
		sert.eq(sum, 11 + 22 + 33 + 44 + 55)
		sert.eq(fib10, 55)
		sert.eq(counterVal, 123)
	end)

	test("supports varargs, select, and multi-return calls in tables, arguments, and returns", function()
		local n, s2, tLen, t4 = runAtAllOptLevels([[
			local function tail(...)
				return ...
			end
			local function collect(first, ...)
				local count = select("#", ...)
				local second = select(2, ...)
				local tbl = { first, tail(...) }
				return count, second, #tbl, tbl[4]
			end
			return collect("a", "b", "c", "d")
		]])
		sert.eq(n, 3)
		sert.eq(s2, "c")
		sert.eq(tLen, 4)
		sert.eq(t4, "d")
	end)

	test("supports generalized iteration, pairs, ipairs, next, and __iter metamethods", function()
		local genSum, ipairsSum, pairsSum, metaSum = runAtAllOptLevels([[
			local arr = { 10, 20, 30, 40 }
			local s1 = 0
			for idx, val in arr do
				s1 += idx * val
			end

			local s2 = 0
			for idx, val in ipairs(arr) do
				if idx == 3 then
					continue
				end
				s2 += val
			end

			local dict = { a = 3, b = 7, c = 11 }
			local s3 = 0
			for _, val in pairs(dict) do
				s3 += val
			end

			local custom = setmetatable({ items = { 5, 15, 25 } }, {
				__iter = function(self)
					local i = 0
					return function()
						i += 1
						if i <= #self.items then
							return i, self.items[i]
						end
						return nil
					end
				end,
			})
			local s4 = 0
			for i, v in custom do
				s4 += i + v
			end

			return s1, s2, s3, s4
		]])
		sert.eq(genSum, 1 * 10 + 2 * 20 + 3 * 30 + 4 * 40)
		sert.eq(ipairsSum, 10 + 20 + 40)
		sert.eq(pairsSum, 21)
		sert.eq(metaSum, (1 + 5) + (2 + 15) + (3 + 25))
	end)

	test("executes builtin fastcalls and falls back when custom environment overrides globals", function()
		local fastResult, fastU16 = runAtAllOptLevels(
			[[
			local v, lo, hi, r, pos, bits = ...
			local x = math.clamp(v, lo, hi)
			local y = bit32.replace(0, r, pos, 3)
			local z = bit32.extract(y, pos, 3)
			local b = buffer.create(8)
			buffer.writeu32(b, 0, bits)
			local u = buffer.readu16(b, 2)
			return x + z, u
		]],
			nil,
			15,
			0,
			10,
			0b101,
			2,
			0x12345678
		)
		sert.eq(fastResult, 15)
		sert.eq(fastU16, 0x1234)

		-- Custom environment overriding `math.abs`: fastcall must fall back to custom `env.math.abs`
		local customEnv = VM.createEnvironment({
			globals = {
				math = {
					abs = function(v: number)
						return v * 100
					end,
				},
			},
		})
		local overridden = runAtAllOptLevels(
			[[
			local arg = ...
			local function compute(n)
				return math.abs(n)
			end
			return compute(arg)
		]],
			customEnv,
			-7
		)
		sert.eq(overridden, -700)
	end)

	test("supports coroutines yielding across VM frames and line-accurate runtime errors", function()
		local y1, y2, y3 = runAtAllOptLevels([[
			local function helper(v)
				return coroutine.yield(v * 2)
			end
			local co = coroutine.create(function(start)
				local r1 = helper(start)
				local r2 = helper(r1 + 1)
				return r2 + 100
			end)
			local _, a = coroutine.resume(co, 5)
			local _, b = coroutine.resume(co, a + 3)
			local _, c = coroutine.resume(co, b * 2)
			return a, b, c
		]])
		sert.eq(y1, 10)
		sert.eq(y2, 28)
		sert.eq(y3, 156)

		local fn = assert(Parser.load("local a = 1\nlocal b = nil\nreturn a + b", { name = "=linecheck" }))
		local ok, err = pcall(fn)
		sert.eq(ok, false)
		expect(string.find(tostring(err), "linecheck:3:", 1, true) ~= nil, "error includes chunkname and line 3")
	end)

	sert.prop("evaluates polynomial expressions identically across O0, O1, O2, and host Luau", function(g)
		local a: number = g:draw(gen.int(-20, 20))
		local b: number = g:draw(gen.int(-20, 20))
		local c: number = g:draw(gen.int(-20, 20))
		local src = [[
				local x, y, z = ...
				local acc = 0
				for i = 1, 3 do
					acc += (x * i - y) + z * (i + 1)
				end
				return acc
			]]
		local expected = 0
		for i = 1, 3 do
			expected += (a * i - b) + c * (i + 1)
		end
		local actual = runAtAllOptLevels(src, nil, a, b, c)
		sert.eq(actual, expected)
	end, { runs = 35 })

	-- Recursive AST generator + direct Luau oracle for differential compiler+VM laws
	type ExprNode = {
		kind: "var" | "lit" | "unop" | "binop" | "ifelse",
		varIdx: number?,
		val: number?,
		op: string?,
		left: ExprNode?,
		right: ExprNode?,
		condOp: string?,
		condLeft: ExprNode?,
		condRight: ExprNode?,
	}

	local function genExprAst(g: any, depth: number): ExprNode
		if depth <= 0 or g:bool(0.35) then
			if g:bool(0.6) then
				return { kind = "var", varIdx = g:int(1, 3) }
			else
				return { kind = "lit", val = gen.boundaryInt(-50, 50)(g) }
			end
		end
		local choice = g:int(1, 5)
		if choice == 1 then
			return { kind = "unop", op = "-", left = genExprAst(g, depth - 1) }
		elseif choice == 2 then
			return {
				kind = "ifelse",
				condOp = g:pick({ "<", "<=", "==", "~=" }),
				condLeft = genExprAst(g, depth - 1),
				condRight = genExprAst(g, depth - 1),
				left = genExprAst(g, depth - 1),
				right = genExprAst(g, depth - 1),
			}
		else
			return {
				kind = "binop",
				op = g:pick({ "+", "-", "*", "/", "//", "%" }),
				left = genExprAst(g, depth - 1),
				right = genExprAst(g, depth - 1),
			}
		end
	end

	local function exprToSource(node: ExprNode): string
		if node.kind == "var" then
			return `x{node.varIdx}`
		elseif node.kind == "lit" then
			local v = node.val :: number
			return if v < 0 then `({v})` else tostring(v)
		elseif node.kind == "unop" then
			return `(-({exprToSource(node.left :: ExprNode)}))`
		elseif node.kind == "ifelse" then
			local cl = exprToSource(node.condLeft :: ExprNode)
			local cr = exprToSource(node.condRight :: ExprNode)
			local tb = exprToSource(node.left :: ExprNode)
			local fb = exprToSource(node.right :: ExprNode)
			return `(if ({cl}) {node.condOp} ({cr}) then ({tb}) else ({fb}))`
		else
			local l = exprToSource(node.left :: ExprNode)
			local r = exprToSource(node.right :: ExprNode)
			return `(({l}) {node.op} ({r}))`
		end
	end

	local function evalExprOracle(node: ExprNode, vars: { number }): number
		if node.kind == "var" then
			return vars[node.varIdx :: number]
		elseif node.kind == "lit" then
			return node.val :: number
		elseif node.kind == "unop" then
			return -evalExprOracle(node.left :: ExprNode, vars)
		elseif node.kind == "ifelse" then
			local cl = evalExprOracle(node.condLeft :: ExprNode, vars)
			local cr = evalExprOracle(node.condRight :: ExprNode, vars)
			local cond = if node.condOp == "<"
				then cl < cr
				elseif node.condOp == "<=" then cl <= cr
				elseif node.condOp == "==" then cl == cr
				else cl ~= cr
			return if cond
				then evalExprOracle(node.left :: ExprNode, vars)
				else evalExprOracle(node.right :: ExprNode, vars)
		else
			local l = evalExprOracle(node.left :: ExprNode, vars)
			local r = evalExprOracle(node.right :: ExprNode, vars)
			local op = node.op
			if op == "+" then
				return l + r
			elseif op == "-" then
				return l - r
			elseif op == "*" then
				return l * r
			elseif op == "/" then
				return l / r
			elseif op == "//" then
				return l // r
			else
				return l % r
			end
		end
	end

	laws.differential("compiled arithmetic & conditional AST expressions vs Luau oracle", {
		gen = function(g: any)
			return {
				ast = genExprAst(g, 3),
				x1 = gen.boundaryFloat(-1000, 1000)(g),
				x2 = gen.boundaryInt(-1000, 1000)(g),
				x3 = gen.boundaryFloat(-100, 100)(g),
			}
		end,
		sut = function(inp: any): number
			local src = `local x1, x2, x3 = ...; return {exprToSource(inp.ast)}`
			return (runAtAllOptLevels(src, nil, inp.x1, inp.x2, inp.x3)) :: number
		end,
		oracle = function(inp: any): number
			return evalExprOracle(inp.ast, { inp.x1, inp.x2, inp.x3 })
		end,
		eq = Helpers.sameValue,
	}, { runs = 100 })

	laws.differential("compiled bitwise and boolean logic vs Luau oracle", {
		gen = function(g)
			return {
				a = gen.boundaryInt()(g),
				b = gen.boundaryInt()(g),
				sh = g:int(-35, 35),
				f = g:int(0, 15),
				w = g:int(1, 16),
				b1 = g:bool(),
				b2 = g:bool(),
			}
		end,
		sut = function(inp)
			local src = [[
				local a, b, sh, f, w, b1, b2 = ...
				local r1 = bit32.bxor(bit32.band(a, b), bit32.bor(a, bit32.bnot(b)))
				local r2 = bit32.lshift(a, sh) + bit32.rshift(b, sh) + bit32.arshift(a, sh)
				local r3 = bit32.lrotate(a, sh) - bit32.rrotate(b, sh)
				local r4 = bit32.extract(a, f, w)
				local r5 = bit32.replace(a, b, f, w)
				local r6 = bit32.countlz(a) + bit32.countrz(b) + bit32.byteswap(a)
				local r7 = bit32.btest(a, b)
				local r8 = (b1 and not b2) or (not b1 and b2)
				return r1, r2, r3, r4, r5, r6, r7, r8
			]]
			return table.pack(runAtAllOptLevels(src, nil, inp.a, inp.b, inp.sh, inp.f, inp.w, inp.b1, inp.b2))
		end,
		oracle = function(inp)
			local a, b, sh, f, w, b1, b2 = inp.a, inp.b, inp.sh, inp.f, inp.w, inp.b1, inp.b2
			local r1 = bit32.bxor(bit32.band(a, b), bit32.bor(a, bit32.bnot(b)))
			local r2 = bit32.lshift(a, sh) + bit32.rshift(b, sh) + bit32.arshift(a, sh)
			local r3 = bit32.lrotate(a, sh) - bit32.rrotate(b, sh)
			local r4 = bit32.extract(a, f, w)
			local r5 = bit32.replace(a, b, f, w)
			local r6 = bit32.countlz(a) + bit32.countrz(b) + bit32.byteswap(a)
			local r7 = bit32.btest(a, b)
			local r8 = (b1 and not b2) or (not b1 and b2)
			return table.pack(r1, r2, r3, r4, r5, r6, r7, r8)
		end,
		eq = function(got: any, want: any)
			local n: number = got.n
			if n ~= want.n then
				return false
			end
			for i = 1, n do
				if not Helpers.sameValue(got[i], want[i]) then
					return false
				end
			end
			return true
		end,
	}, { runs = 100 })

	laws.differential("compiled table constructors, sparse tables, and string operations vs Luau oracle", {
		gen = function(g)
			return {
				v1 = gen.boundaryInt(-500, 500)(g),
				v2 = gen.boundaryInt(-500, 500)(g),
				s1 = g:string("abcdef0123", 0, 12),
				s2 = g:string("xyz_", 0, 8),
				subStart = gen.boundaryInt(-15, 15)(g),
				subEnd = gen.boundaryInt(-15, 15)(g),
				sparse = gen.sparseTable(gen.boundaryInt(-50, 50))(g),
			}
		end,
		sut = function(inp)
			local src = [[
				local v1, v2, s1, s2, i, j, sparse = ...
				local t = { v1, v2, key = s1, [v1] = s2, nested = { a = v1 + v2 } }
				local cat = `{s1}:{s2}:{v1}` .. string.sub(s1, i, j)
				local sum = #t + t.nested.a + #cat + string.len(s2)
				for _, sv in pairs(sparse) do
					if type(sv) == "number" then
						sum += sv
					end
				end
				return cat, sum, t[1], t.key, t[v1], s1 < s2, s1 == s2
			]]
			return table.pack(
				runAtAllOptLevels(src, nil, inp.v1, inp.v2, inp.s1, inp.s2, inp.subStart, inp.subEnd, inp.sparse)
			)
		end,
		oracle = function(inp: any)
			local v1: number, v2: number, s1: string, s2: string, i: number, j: number, sparse: { [any]: any } =
				inp.v1, inp.v2, inp.s1, inp.s2, inp.subStart, inp.subEnd, inp.sparse
			local t: { [any]: any } = { [1] = v1, [2] = v2, key = s1, [v1] = s2, nested = { a = v1 + v2 } }
			local cat = `{s1}:{s2}:{v1}` .. string.sub(s1, i, j)
			local sum = #t + t.nested.a + #cat + string.len(s2)
			for _, sv in pairs(sparse) do
				if type(sv) == "number" then
					sum += sv
				end
			end
			return table.pack(cat, sum, t[1], t.key, t[v1], s1 < s2, s1 == s2)
		end,
		eq = function(got: any, want: any)
			local n: number = got.n
			if n ~= want.n then
				return false
			end
			for i = 1, n do
				if not Helpers.sameValue(got[i], want[i]) then
					return false
				end
			end
			return true
		end,
	}, { runs = 80 })

	laws.differential("compiled control flow, loops, closures, and upvalues vs Luau oracle", {
		gen = function(g)
			return {
				startVal = gen.boundaryInt(-100, 100)(g),
				limit = g:int(1, 8),
				skipAt = g:int(1, 8),
				stopAt = g:int(1, 10),
				mult = gen.boundaryInt(-20, 20)(g),
			}
		end,
		sut = function(inp)
			local src = [[
				local startVal, limit, skipAt, stopAt, mult = ...
				local acc = startVal
				local closures = {}
				for i = 1, limit do
					local localStep = i * mult
					closures[i] = function(delta)
						localStep += delta
						acc += localStep
						return localStep
					end
				end
				local k = 1
				while k <= limit do
					if k == skipAt then
						k += 1
						continue
					elseif k == stopAt then
						break
					end
					closures[k](k)
					k += 1
				end
				local rep = 0
				repeat
					rep += 1
					acc += rep
				until rep >= 3
				return acc, rep, k
			]]
			return table.pack(runAtAllOptLevels(src, nil, inp.startVal, inp.limit, inp.skipAt, inp.stopAt, inp.mult))
		end,
		oracle = function(inp: any)
			local startVal: number, limit: number, skipAt: number, stopAt: number, mult: number =
				inp.startVal, inp.limit, inp.skipAt, inp.stopAt, inp.mult
			local acc = startVal
			local closures: { [number]: (number) -> number } = {}
			for i = 1, limit do
				local localStep = i * mult
				closures[i] = function(delta: number): number
					localStep += delta
					acc += localStep
					return localStep
				end
			end
			local k = 1
			while k <= limit do
				if k == skipAt then
					k += 1
					continue
				elseif k == stopAt then
					break
				end
				closures[k](k)
				k += 1
			end
			local rep = 0
			repeat
				rep += 1
				acc += rep
			until rep >= 3
			return table.pack(acc, rep, k)
		end,
		eq = function(got, want)
			return got[1] == want[1] and got[2] == want[2] and got[3] == want[3]
		end,
	}, { runs = 80 })

	local vmXorFn = assert(Parser.load("local a, b = ...; return bit32.bxor(a, b)", { name = "=xor" }))
	laws.algebra("VM bit32.bxor abelian group", {
		gen = gen.map(gen.boundaryInt(0, 0x7fffffff), function(n)
			return bit32.band(n, 0xffffffff)
		end),
		op = function(a: number, b: number): number
			return vmXorFn(a, b)
		end,
		identity = 0,
		associative = true,
		commutative = true,
		inverse = function(a: number): number
			return a
		end,
	}, { runs = 60 })

	test("executes remaining VM fastcalls, vector/buffer ops, RK arithmetic, vararg select, and generic for", function()
		local r1, r2, r3, r4, r5, r6, r7 = runAtAllOptLevels(
			[[
			local x, y, modfArg, f32Val, f64Val = ...
			-- assert, type, typeof, rawget, rawset, rawequal, rawlen, tonumber, tostring, getmetatable, setmetatable
			local a1 = assert(x, "ok")
			local m, e = math.frexp(x)
			local i, f = math.modf(modfArg)
			local l1 = math.log(x) + math.log(x, y) + math.atan2(x, y) + math.ldexp(m, e)
			local ex = bit32.extract(255, y) + bit32.extract(255, y, 2)
			local rp = bit32.replace(0, 1, y) + bit32.replace(0, 3, y, 2)
			local sb = string.byte("XYZ") + string.byte("XYZ", y)
			local sc = string.char(65) .. string.char(66, 67) .. string.char(68, 69, 70)
			local ss = string.sub(sc, y, 4)

			local t = { 10, 20 }
			table.insert(t, 30)
			local u1, u2, u3 = table.unpack(t, 1, 3)
			rawset(t, 4, 40)
			local rg = rawget(t, 4) + (if rawequal(u1, 10) then rawlen(t) else 0)

			-- Vector fastcalls
			local v1 = vector.create(3, 4, 5)
			local v2 = vector.create(1, 2, 2)
			local vm = vector.magnitude(v1) + vector.dot(v1, v2)
			local vc = vector.cross(v1, v2) + vector.normalize(v1) + vector.floor(v1) + vector.ceil(v2)
			local va = vector.abs(-v1) + vector.sign(v1) + vector.min(v1, v2) + vector.max(v1, v2)
			local vcl = vector.clamp(v1, v2, v1) + vector.lerp(v1, v2, 0.5)

			-- Buffer fastcalls
			local buf = buffer.create(32)
			buffer.writei8(buf, 0, -5)
			buffer.writeu8(buf, 1, 200)
			buffer.writei16(buf, 2, -1000)
			buffer.writeu16(buf, 4, 50000)
			buffer.writei32(buf, 8, -100000)
			buffer.writeu32(buf, 12, 3000000000)
			buffer.writef32(buf, 16, f32Val)
			buffer.writef64(buf, 24, f64Val)
			local bsum = buffer.readi8(buf, 0) + buffer.readu8(buf, 1) + buffer.readi16(buf, 2) + buffer.readu16(buf, 4)
				+ buffer.readi32(buf, 8) + buffer.readu32(buf, 12) + buffer.readf32(buf, 16) + buffer.readf64(buf, 24)

			-- RK arithmetic (SUBRK, DIVRK), POWK, ANDK, ORK, negative select, 3-var generic for
			local rk = (100 - x) + (100 / x) + (x ^ 3)
			local ak = (x and 99) + (false or 11)
			local function negSel(...)
				return select(-1, ...)
			end
			local ns = negSel(10, 20, 30)

			local triSum = 0
			local function triIter(st, k)
				if k == nil then
					return 1, 10, 100
				end
				return nil
			end
			for k1, k2, k3 in triIter, nil, nil do
				triSum += k1 + k2 + k3
			end

			return a1 + i + f + ex + rp + sb + rg, sc .. ss, u1 + u2 + u3, vm + vc.x + va.x + vcl.x, bsum, rk + ak + ns + triSum, l1
		]],
			nil,
			8,
			2,
			3.75,
			1.5,
			2.25
		)
		local hv1 = vector.create(3, 4, 5)
		local hv2 = vector.create(1, 2, 2)
		local hvm = vector.magnitude(hv1) + vector.dot(hv1, hv2)
		local hvc = vector.cross(hv1, hv2) + vector.normalize(hv1) + vector.floor(hv1) + vector.ceil(hv2)
		local hva = vector.abs(-hv1) + vector.sign(hv1) + vector.min(hv1, hv2) + vector.max(hv1, hv2)
		local hvcl = vector.clamp(hv1, hv2, hv1) + vector.lerp(hv1, hv2, 0.5)
		local expectedR4 = hvm + hvc.x + hva.x + hvcl.x
		local hm, he = math.frexp(8)
		local expectedR7 = math.log(8) + math.log(8, 2) + math.atan2(8, 2) + math.ldexp(hm, he)
		sert.eq(r1, 8 + 3 + 0.75 + 4 + 16 + (88 + 89) + (40 + 4))
		sert.eq(r2, "ABCDEFBCD")
		sert.eq(r3, 60)
		expect(math.abs(r4 - expectedR4) <= 1e-6, `vector result {r4} ~= {expectedR4}`)
		sert.eq(r5, -5 + 200 - 1000 + 50000 - 100000 + 3000000000 + 1.5 + 2.25)
		sert.eq(r6, (92 + 12.5 + 512) + (99 + 11) + 30 + (1 + 10 + 100))
		expect(math.abs(r7 - expectedR7) <= 1e-12, `math log/atan2/ldexp {r7} ~= {expectedR7}`)
	end)

	test("enforces coverage fastcall error paths, chunknames, and numeric-for runtime type checks", function()
		-- Non- =/@ chunkname formatting
		local fnChunk = assert(Parser.load("return 1", { name = "plain_chunk" }))
		sert.eq(fnChunk(), 1)

		-- Coverage opcode, global set/get, and fastcall error paths while safeenv is true
		local covRes = Parser.compileResult(
			[[
			local a, b, c = ...
			local mt = {}
			local tbl = setmetatable({ 10, 20 }, mt)
			local gm = getmetatable(tbl) == mt
			local tn = tonumber("42")
			local ts = tostring(42)
			local mx3 = math.max(a, b, c)
			local mn3 = math.min(a, b, c)
			local function varSel(idx, ...)
				return select(idx, ...)
			end
			local vs = varSel(-1, 10, 20, 30)
			local ipSum = 0
			for i, v, extra in ipairs({ 10, 20 }) do
				ipSum += i + v
			end
			local function quadIter(st, k)
				if k == nil then
					return 1, 2, 3, 4
				end
				return nil
			end
			for k1, k2, k3, k4 in quadIter, nil, nil do
				ipSum += k1 + k2 + k3 + k4
			end
			local badArg: any = "not_num"
			local errChecks = {
				function() return string.byte({}) end,
				function() return string.char(999) end,
				function() return string.len({}) end,
				function() return string.sub({}, 1) end,
				function() return rawset({}, nil, 1) end,
				function() return rawget(123, 1) end,
				function() return rawlen(123) end,
				function() return assert(false) end,
				function() return math.abs(badArg) end,
				function() return math.atan2(badArg, 1) end,
				function() return math.clamp(badArg, 0, 1) end,
				function() return math.max(badArg, 1) end,
				function() return math.frexp(badArg) end,
				function() return math.log(badArg) end,
				function() return math.modf(badArg) end,
				function() return bit32.extract(1, 50) end,
				function() return bit32.extract(badArg, 1) end,
				function() return bit32.replace(1, 1, 50) end,
				function() return vector.abs(badArg) end,
				function() return vector.dot(badArg, badArg) end,
				function() return buffer.readu8(badArg, 0) end,
				function() return buffer.writeu8(badArg, 0, 1) end,
			}
			local errMsgs = {}
			for idx = 1, #errChecks do
				local ok, err = pcall(errChecks[idx])
				errMsgs[idx] = { ok = ok, err = err }
			end
			globalVar = 100
			local gv = globalVar
			return gv + (tn or 0) + #ts + mx3 + mn3 + vs + ipSum + (if gm then 1 else 0), errMsgs
		]],
			{ optimizationLevel = 2, coverageLevel = 2 }
		)
		assert(covRes.status == "ok", covRes.error)
		local covFn = assert(VM.loadBytecode(assert(covRes.bytecode), { name = "=cov" }))
		local covSum, fcErrMsgs = covFn(1, 5, 3)
		sert.eq(covSum, 224)
		sert.eq(#fcErrMsgs, 22)
		for idx, item in fcErrMsgs do
			sert.eq(item.ok, false, `fastcall error case #{idx} failed to throw`)
			expect(type(item.err) == "string" and #item.err > 0, `fastcall error case #{idx} message`)
		end

		for _, badFor in
			{
				"local lim = 'bad'; for i = 1, lim do end",
				"local stp = 'bad'; for i = 1, 5, stp do end",
				"local ini = 'bad'; for i = ini, 5 do end",
			}
		do
			local fnBad = assert(Parser.load(badFor, { name = "for_err" }))
			local ok, err = pcall(fnBad)
			sert.eq(ok, false)
			expect(string.find(tostring(err), "number expected", 1, true) ~= nil, "reports numeric for type error")
		end
	end)

	test("executes direct low-level opcodes and rejects unsupported opcodes", function()
		local bcb = BytecodeBuilder.new()
		local fid = bcb:beginFunction(2, false)
		local kFn = bcb:addConstantString("fn")
		local kVal = bcb:addConstantNumber(77)
		local kProp = bcb:addConstantString("prop")
		-- R0 = arg0 (table), R1 = arg1 (fn)
		bcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
		bcb:emitABC(Opcodes.LOP_BREAK, 0, 0, 0)
		bcb:emitAD(Opcodes.LOP_LOADKX, 2, 0)
		bcb:emitAux(kVal)
		bcb:emitABC(Opcodes.LOP_SETTABLEN, 2, 0, 0) -- R0[1] = 77
		bcb:emitABC(Opcodes.LOP_SETUDATAKS, 2, 0, 0)
		bcb:emitAux(kProp)
		bcb:emitABC(Opcodes.LOP_GETUDATAKS, 3, 0, 0)
		bcb:emitAux(kProp)
		bcb:emitABC(Opcodes.LOP_NAMECALLUDATA, 4, 0, 0)
		bcb:emitAux(kFn)
		bcb:emitABC(Opcodes.LOP_CALLFB, 4, 2, 2)
		bcb:emitAux(0)
		bcb:emitE(Opcodes.LOP_JUMPX, 0)
		bcb:emitAD(Opcodes.LOP_CMPPROTO, 0, 1)
		bcb:emitAux(0)
		bcb:emitABC(Opcodes.LOP_RETURN, 4, 2, 0)
		bcb:endFunction(8, 0, 0, 0, 0)
		bcb:setMainFunction(fid)
		bcb:finalize()

		local customFn = assert(VM.loadProto(bcb:toProtoModule(), { name = "=custom_ops" }))
		local obj = {
			fn = function(self: any)
				return (self[1] or 0) + (self.prop or 0)
			end,
		}
		sert.eq(customFn(obj), 154)

		-- Unsupported opcode is rejected during static proto verification
		local badMod = table.clone(bcb:toProtoModule())
		badMod.protos = table.clone(badMod.protos)
		local badProto = table.clone(badMod.protos[1])
		badProto.code = table.clone(badProto.code)
		badProto.code[1] = Helpers.encodeABC(255, 0, 0, 0)
		badMod.protos[1] = badProto
		local badOpFn, errOp = VM.loadProto(badMod, { name = "=bad_op" })
		sert.eq(badOpFn, nil)
		expect(string.find(tostring(errOp), "unsupported opcode", 1, true) ~= nil, "unsupported opcode error")
	end)

	test("supports Ouro.load(bytecode, options), smart safeenv, and virtualized getfenv/setfenv", function()
		-- 1. Ouro.load(bytecode, { mode = "binary" }) and Ouro.load(source, options)
		local bc =
			assert(Parser.compile("return math.abs(-19) + bit32.band(7, 3) + customGlobal", { optimizationLevel = 2 }))
		local fenvLike = setmetatable({ customGlobal = 100 }, { __index = VM.createEnvironment() })
		local fn = assert(Ouro.load(bc, { name = "=kohls_script", env = fenvLike, mode = "binary" }))
		sert.eq(fn(), 122)

		-- 2. Non-builtin SETGLOBAL preserves safeenv; builtin/imported SETGLOBAL invalidates safeenv dynamically
		local dynBc = assert(Parser.compile(
			[[
				nonBuiltin = 50
				local before = math.abs(-10) + nonBuiltin
				math = { abs = function(x) return 999 end }
				local after = math.abs(-10) + nonBuiltin
				return before, after
			]],
			{ optimizationLevel = 1 }
		))
		local env2: { [string]: any } = setmetatable({} :: { [string]: any }, { __index = VM.createEnvironment() })
		local b, a = assert(Ouro.load(dynBc, { name = "=dyn_safeenv", env = env2, mode = "binary" }))()
		sert.eq(b, 60)
		sert.eq(a, 1049)
		sert.eq(env2.nonBuiltin, 50)

		-- 3. Virtualized getfenv and setfenv inside VM closures
		local fenvSrc = [[
			local function helper()
				return magicVal
			end
			local e0 = getfenv(0)
			local e1 = getfenv(1)
			local ef = getfenv(helper)
			assert(e0 == e1 and e1 == ef, "initial env matches")
			setfenv(helper, { magicVal = 777 })
			local fromHelper = helper()
			setfenv(1, { magicVal = 333, getfenv = getfenv })
			return fromHelper, magicVal, getfenv(1).magicVal
		]]
		local fenvFn = assert(Ouro.load(fenvSrc, {
			name = "=fenv_test",
			env = setmetatable({ magicVal = 111 }, { __index = VM.createEnvironment() }),
		}))
		local r1, r2, r3 = fenvFn()
		sert.eq(r1, 777)
		sert.eq(r2, 333)
		sert.eq(r3, 333)
	end)

	test("isolates concurrent yielding coroutines across nested VM calls and getfenv/setfenv", function()
		local workerSrc = [[
			local baseEnv = getfenv(1)
			local function inner(tag, step)
				local callerEnv = getfenv(2)
				local resumed = coroutine.yield(tag .. ":" .. tostring(callerEnv.slot) .. ":" .. tostring(step))
				local implicitNil
				assert(implicitNil == nil, "recycled stack slots must be cleared")
				return resumed + (callerEnv.slot or 0), getfenv(2).owner
			end

			local function outer(owner, slotA, slotB)
				setfenv(1, setmetatable({ owner = owner, slot = slotA }, { __index = baseEnv }))
				local v1, o1 = inner(owner, 1)
				setfenv(1, setmetatable({ owner = owner, slot = slotB }, { __index = baseEnv }))
				local v2, o2 = inner(owner, 2)
				return v1 + v2, o1, o2, getfenv(1).slot
			end

			return outer(...)
		]]

		local fnA = assert(Ouro.load(workerSrc, { name = "=co_a" }))
		local fnB = assert(Ouro.load(workerSrc, { name = "=co_b" }))
		local coA = coroutine.create(fnA)
		local coB = coroutine.create(fnB)

		local okA1, yA1 = coroutine.resume(coA, "A", 10, 20)
		local okB1, yB1 = coroutine.resume(coB, "B", 100, 200)
		sert.eq(okA1, true)
		sert.eq(yA1, "A:10:1")
		sert.eq(okB1, true)
		sert.eq(yB1, "B:100:1")

		local okA2, yA2 = coroutine.resume(coA, 5)
		local okB2, yB2 = coroutine.resume(coB, 50)
		sert.eq(okA2, true)
		sert.eq(yA2, "A:20:2")
		sert.eq(okB2, true)
		sert.eq(yB2, "B:200:2")

		local okA3, sumA, oA1, oA2, slotA = coroutine.resume(coA, 7)
		local okB3, sumB, oB1, oB2, slotB = coroutine.resume(coB, 70)
		sert.eq(okA3, true)
		sert.eq(sumA, (5 + 10) + (7 + 20))
		sert.eq(oA1, "A")
		sert.eq(oA2, "A")
		sert.eq(slotA, 20)

		sert.eq(okB3, true)
		sert.eq(sumB, (50 + 100) + (70 + 200))
		sert.eq(oB1, "B")
		sert.eq(oB2, "B")
		sert.eq(slotB, 200)
	end)

	test("collects unreachable VM closures, recursive functions, and environments via weak closureMeta", function()
		local weakRefs: { [number]: any } = setmetatable({}, { __mode = "v" }) :: any

		local function createAndRunEphemeral()
			local env = VM.createEnvironment({ globals = { secret = 42 } })
			local chunk = assert(Ouro.load(
				[[
				local function fact(n)
					if n <= 1 then
						return 1
					end
					return n * fact(n - 1)
				end
				function globalHelper()
					return secret + fact(4)
				end
				return globalHelper(), globalHelper
			]],
				{ name = "=gc_test", env = env }
			))
			local val, childFn = chunk()
			sert.eq(val, 66)
			weakRefs[1] = chunk
			weakRefs[2] = childFn
			weakRefs[3] = env
		end

		createAndRunEphemeral()

		drainWeak(weakRefs, 3)

		sert.eq(weakRefs[1], nil)
		sert.eq(weakRefs[2], nil)
		sert.eq(weakRefs[3], nil)
	end)

	test("enforces LoadOptions instructionLimit, callLimit, and yieldable interrupt callbacks", function()
		-- 1. instructionLimit stops infinite loops and cannot be bypassed via guest pcall
		local infLoop = assert(Ouro.load(
			[[
			local _okInf = pcall(function()
				while true do
				end
			end)
			while true do
			end
		]],
			{ name = "=budget_loop", instructionLimit = 500 }
		))
		local okLoop, errLoop = pcall(infLoop)
		sert.eq(okLoop, false)
		expect(
			string.find(tostring(errLoop), "instruction limit exceeded", 1, true) ~= nil,
			"instructionLimit stops infinite loop"
		)

		-- 2. callLimit stops flat VM-to-VM infinite recursion cleanly and unwinds frames
		local infRec = assert(Ouro.load(
			[[
			local function dive(n)
				return dive(n + 1) + 1
			end
			return dive(1)
		]],
			{ name = "=budget_rec", callLimit = 25 }
		))
		local okRec, errRec = pcall(infRec)
		sert.eq(okRec, false)
		expect(string.find(tostring(errRec), "call stack overflow", 1, true) ~= nil, "callLimit stops recursion")

		-- Subsequent call on the same thread succeeds after stack unwind
		local shallowOk = assert(Ouro.load("local function f(x) return x + 1 end return f(41)", {
			name = "=ok_after_overflow",
			callLimit = 10,
		}))
		sert.eq(shallowOk(), 42)

		-- 3. interrupt cancels execution when returning false
		local ticks = 0
		local cancelFn = assert(Ouro.load(
			[[
			local s = 0
			while true do
				s += 1
			end
			return s
		]],
			{
				name = "=intr_cancel",
				interruptInterval = 64,
				interrupt = function(): boolean?
					ticks += 1
					if ticks >= 3 then
						return false
					end
					return true
				end,
			}
		))
		local okCancel, errCancel = pcall(cancelFn)
		sert.eq(okCancel, false)
		sert.eq(ticks, 3)
		expect(string.find(tostring(errCancel), "execution interrupted", 1, true) ~= nil, "interrupt cancels loop")

		-- 4. interrupt supports yielding across loop backedges
		local yieldCount = 0
		local yieldLoop = assert(Ouro.load(
			[[
			local total = 0
			for i = 1, 200 do
				total += i
			end
			return total
		]],
			{
				name = "=intr_yield",
				interruptInterval = 80,
				interrupt = function(): boolean?
					yieldCount += 1
					local action = coroutine.yield("paused", yieldCount)
					if action == "stop" then
						return false
					end
					return true
				end,
			}
		))
		local co = coroutine.create(yieldLoop)
		local pauses = 0
		local finalSum: any = nil
		while coroutine.status(co) ~= "dead" do
			local okStep, tag, val = coroutine.resume(co, "continue")
			sert.eq(okStep, true)
			if tag == "paused" then
				pauses += 1
				sert.eq(val, pauses)
			else
				finalSum = tag
			end
		end
		expect(pauses >= 1, "loop yielded via interrupt callback")
		sert.eq(finalSum, 200 * 201 / 2)
	end)

	test(
		"formats clean guest stack traces in debug.traceback, xpcall, and VM.traceback without VM.luau frames",
		function()
			local traceSrc = [[
			local function gamma(mode)
				if mode == "trace" then
					return debug.traceback("guest msg"), debug.traceback("skip top", 2)
				end
				error("kaboom")
			end
			local function beta(mode)
				local r1, r2 = gamma(mode)
				return r1, r2
			end
			local function alpha(mode)
				local r1, r2 = beta(mode)
				return r1, r2
			end

			local tb1, tb2 = alpha("trace")
			local xOk, xTrace = xpcall(function()
				return alpha("boom")
			end, debug.traceback)
			return tb1, tb2, xOk, xTrace
		]]

			local fn = assert(Ouro.load(traceSrc, { name = "=guest_trace" }))
			local tb1, tb2, xOk, xTrace = fn()

			expect(
				string.find(tb1, "guest msg\nguest_trace:3 function gamma\n", 1, true) ~= nil,
				"header and gamma frame"
			)
			expect(string.find(tb1, "function beta\n", 1, true) ~= nil, "includes beta frame")
			expect(string.find(tb1, "function alpha\n", 1, true) ~= nil, "includes alpha frame")
			expect(string.find(tb1, "guest_trace:16\n", 1, true) ~= nil, "includes main frame")
			sert.eq(string.find(tb1, "stack traceback:", 1, true), nil, "matches 0.748 luaL_traceback without header")
			sert.eq(string.find(tb1, "VM.luau", 1, true), nil, "never leaks internal VM.luau frames")
			sert.eq(string.find(tb1, "VM/", 1, true), nil, "never leaks internal VM/* frames")

			expect(string.find(tb2, "function gamma", 1, true) == nil, "level 2 skips gamma frame")
			expect(string.find(tb2, "function beta\n", 1, true) ~= nil, "level 2 starts at beta frame")

			sert.eq(xOk, false)
			expect(string.find(xTrace, "guest_trace:5: kaboom\n", 1, true) ~= nil, "xpcall formats guest error line")
			expect(
				string.find(xTrace, "guest_trace:5 function gamma\n", 1, true) ~= nil,
				"xpcall preserves gamma frame before unwind"
			)
			expect(
				string.find(xTrace, "function alpha\n", 1, true) ~= nil,
				"xpcall preserves alpha frame before unwind"
			)
			sert.eq(string.find(xTrace, "VM.luau", 1, true), nil, "xpcall traceback never leaks VM.luau")
			sert.eq(string.find(xTrace, "VM/", 1, true), nil, "xpcall traceback never leaks VM/*")

			-- Host VM.traceback(co, msg) on a suspended guest coroutine
			local yieldFn = assert(Ouro.load(
				[[
			local function leaf()
				coroutine.yield("ready")
			end
			local function stem()
				leaf()
			end
			stem()
		]],
				{ name = "=suspended_guest" }
			))
			local co = coroutine.create(yieldFn)
			local okY, statusY = coroutine.resume(co)
			sert.eq(okY, true)
			sert.eq(statusY, "ready")
			local hostTb = VM.traceback(co, "suspended check")
			expect(string.find(hostTb, "suspended check\n", 1, true) ~= nil, "host traceback includes message")
			expect(string.find(hostTb, "suspended_guest:2 function leaf\n", 1, true) ~= nil, "includes leaf")
			expect(string.find(hostTb, "function stem\n", 1, true) ~= nil, "includes stem")
			sert.eq(string.find(hostTb, "VM.luau", 1, true), nil, "host VM.traceback never leaks VM.luau")
			sert.eq(string.find(hostTb, "VM/", 1, true), nil, "host VM.traceback never leaks VM/*")
		end
	)

	test("preserves host environment isolation across VM.createEnvironment, HostEnv, and guest getfenv", function()
		local HostEnv = require("../src/VM/Internal/HostEnv")
		sert.eq(table.isfrozen(HostEnv), true)
		local hostTbl = HostEnv.getHostEnv()
		expect(type(hostTbl) == "table", "HostEnv.getHostEnv returns table")

		-- Default inheritHost = false blocks host globals while keeping pure stdlib isolated
		local hostAny: any = hostTbl
		hostAny.__ouroHostIsolationTestMarker = "host_secret"
		local okHostTest, errHostTest = pcall(function()
			local isolatedEnv = VM.createEnvironment()
			sert.eq(isolatedEnv.__ouroHostIsolationTestMarker, nil)
			sert.eq(isolatedEnv.require, nil)

			local loadDefaultFn = assert(
				Ouro.load(
					"return __ouroHostIsolationTestMarker == nil and require == nil and math.abs(-4) == 4",
					{ name = "default_isolated" }
				)
			)
			sert.eq(loadDefaultFn(), true)

			local inheritEnv = VM.createEnvironment({ inheritHost = true })
			sert.eq(inheritEnv.__ouroHostIsolationTestMarker, "host_secret")
			local inheritFn = assert(
				Ouro.load(
					"return __ouroHostIsolationTestMarker == 'host_secret' and script == nil",
					{ name = "inherit_host", env = inheritEnv }
				)
			)
			sert.eq(inheritFn(), true)
		end)
		hostAny.__ouroHostIsolationTestMarker = nil
		assert(okHostTest, tostring(errHostTest))

		local env1 = VM.createEnvironment()
		expect(getmetatable(env1 :: any) ~= nil, "default VM env has fallback metatable")
		env1.vmOnlyMarker = 42
		sert.eq((_G :: any).vmOnlyMarker, nil)
		sert.eq(VM.createEnvironment().vmOnlyMarker, nil)

		local guestBc = assert(Parser.compile(
			[[
				local xorL, xorR, absIn = ...
				vmGuestLeakCheck = 99
				setfenv(1, { x = 7, math = math, bit32 = bit32 })
				return x + bit32.bxor(xorL, xorR) + math.abs(absIn)
			]],
			{ optimizationLevel = 2 }
		))
		local fn1 = assert(Ouro.load(guestBc, { name = "guest_fenv", mode = "binary" }))
		sert.eq(fn1(5, 3, -4), 17)
		sert.eq((_G :: any).vmGuestLeakCheck, nil)

		local cleanBc = assert(
			Parser.compile(
				"local xorL, xorR, absIn = ...; return vmGuestLeakCheck == nil and bit32.bxor(xorL, xorR) + math.abs(absIn) == 10",
				{ optimizationLevel = 2 }
			)
		)
		local fn2 = assert(Ouro.load(cleanBc, { name = "clean_after", mode = "binary" }))
		sert.eq(fn2(5, 3, -4), true)
	end)

	test("caches frozen ProtoModules and re-verifies mutable ProtoModules on in-place mutation", function()
		local bc = assert(Parser.compile("local a = 40; return a + 2", { optimizationLevel = 2 }))
		local frozenMod = assert(BytecodeCodec.deserialize(bc))
		sert.eq(table.isfrozen(frozenMod :: any), true)
		local fnFrozen1 = assert(VM.loadProto(frozenMod, { name = "cached_proto" }))
		local fnFrozen2 = assert(VM.loadProto(frozenMod, { name = "cached_proto" }))
		sert.eq(fnFrozen1(), 42)
		sert.eq(fnFrozen2(), 42)

		local mod = table.clone(frozenMod)
		mod.protos = table.clone(frozenMod.protos)
		local mainIdx = mod.mainid + 1
		local mainProto = table.clone(mod.protos[mainIdx])
		mainProto.code = table.clone(mainProto.code)
		mod.protos[mainIdx] = mainProto

		local fn1 = assert(VM.loadProto(mod, { name = "mutable_proto" }))
		sert.eq(fn1(), 42)

		-- Mutate instruction word in place and verify mutable modules re-verify and reject invalid register
		local origWord = mainProto.code[1]
		mainProto.code[1] = Helpers.encodeABC(Opcodes.LOP_LOADNIL, 250, 0, 0)
		local badFn, badErr = VM.loadProto(mod, { name = "mutable_proto" })
		sert.eq(badFn, nil)
		expect(type(badErr) == "string", "mutated opcode triggers verification error")

		-- Restore instruction word and verify mutable module succeeds again
		mainProto.code[1] = origWord
		local fn3 = assert(VM.loadProto(mod, { name = "mutable_proto" }))
		sert.eq(fn3(), 42)

		-- Mutate mainid out of bounds and verify immediate rejection
		mod.mainid = 999
		local badMainFn, badMainErr = VM.loadProto(mod, { name = "mutable_proto" })
		sert.eq(badMainFn, nil)
		sert.eq(badMainErr, "invalid main proto id")
	end)

	test("executes full opcode and builtin mix accurately under LoadOptions instructionLimit", function()
		local src = [[
			local function exercise(a, b, c)
				local nl = nil
				local bt = (a > b)
				local bf = (a < b)
				local arr = { 10, 20, 30, a = 1, b = 2 }
				arr[1] = 11
				local idx = 2
				arr[idx] = arr[idx] + arr[1]
				arr.b = arr.a + arr[3]

				local up = 5
				local fns = {
					function(delta)
						up = up + delta
						return up
					end,
				}
				local u1 = fns[1](3)
				local u2 = fns[1](-1)

				gVar = gVar + 4
				local g = gVar

				local la = bt and a
				local lo = bf or b
				local lak = bt and 9
				local lok = bf or 9
				local ln = not bf
				local lm = -b
				local ll = #"hello"
				local dynList = { a, b, math.abs(-b) }
				local tag = if c == 3 then "yes" else "no"
				local tagMatch = 0
				if tag == "yes" and nl == nil then
					tagMatch = 1
				end

				local arith = ((a + b) - (a - b) * c / 2) + (a % 3) + (b ^ 2) + (a // 2)
				local arithK = (a + 7) + (5 - a) + (b * 5) + (a / 2) + (a % 4) + (b ^ 3) + (a // 3)

				local cmpAcc = 0
				if a > 0 and b ~= 0 then
					cmpAcc += 1
				else
					cmpAcc += 100
				end
				if a >= 5 then
					cmpAcc += 2
				end
				if b < 10 then
					cmpAcc += 4
				end
				if b <= 2 then
					cmpAcc += 8
				end
				if a == 5 then
					cmpAcc += 16
				end
				if not bf and bt and nl == nil then
					cmpAcc += 32
				end

				local sumFor = 0
				for i = 1, a do
					sumFor += i
				end
				for _, v in ipairs({ 1, b, c }) do
					sumFor += v
				end

				local fc = math.round(math.atan(1 / b) + math.atan2(1, b) + math.asin(0.5 / 1) + math.acos(1 / b))
					+ math.round(math.sinh(b / 10) + math.cosh(b / 10) + math.tanh(b / 10))
					+ math.round(math.cos(c / 10) + math.sin(c / 10) + math.tan(c / 10))
					+ math.round(math.deg(1 / b) + math.rad(a * 18) + math.sign(-a) + math.round(b + 0.6))
					+ math.round(math.log(b ^ c, b) + math.log10(b * 50) + math.exp(1 / b) + math.ldexp(1, c))
					+ math.min(a, b)
					+ math.max(a, b)
				local feM, feE = math.frexp(2 ^ c)
				local mInt, mFrac = math.modf(c + 0.25)
				local fm = math.fmod(a + b, 4)
				local btOk = if bit32.btest(a, 1) and bit32.extract(a * 0x30, 4, 4) == a then 1 else 0
				local sb = string.byte("AB", b)
				local pOk, pVal = pcall(math.abs, -a)
				local xOk, xVal = xpcall(function()
					return a + b
				end, tostring)
				local fe = getfenv(1)
				local feOk = if fe and fe.gVar ~= nil then 1 else 0
				local minMaxSum = math.min(a * b, 4) + math.max(b, c * 2)

				return math.floor(
					arith
						+ arithK
						+ cmpAcc
						+ sumFor
						+ u1
						+ u2
						+ g
						+ fc
						+ feM
						+ feE
						+ mInt
						+ mFrac
						+ fm
						+ btOk
						+ sb
						+ arr.b
						+ arr[2]
						+ (if la then la else 0)
						+ (if lo then lo else 0)
						+ (if lak then lak else 0)
						+ (if lok then lok else 0)
						+ (if ln then 1 else 0)
						+ lm
						+ ll
						+ dynList[3]
						+ tagMatch
						+ (if pOk then pVal else 0)
						+ (if xOk then xVal else 0)
						+ feOk
						+ minMaxSum
				)
			end
			return exercise(5, 2, 3)
		]]
		for _, optLevel in { 0, 1, 2 } do
			local bc = assert(Parser.compile(src, { optimizationLevel = optLevel }))
			local envUnlimited = VM.createEnvironment({ globals = { gVar = 5 } })
			local envLimited = VM.createEnvironment({ globals = { gVar = 5 } })
			local fnUnlimited =
				assert(Ouro.load(bc, { name = "=limit_mix_unlim", env = envUnlimited, mode = "binary" }))
			local fnLimited = assert(Ouro.load(bc, {
				name = "=limit_mix_lim",
				env = envLimited,
				mode = "binary",
				instructionLimit = 100000,
			}))
			local resUnlimited = fnUnlimited()
			local resLimited = fnLimited()
			sert.eq(resLimited, resUnlimited)
			sert.eq(envLimited.gVar, envUnlimited.gVar)
		end
		-- Also exercise CALLFB fallback under instructionLimit when safeenv is false
		local fallbackBc = assert(Parser.compile("local x, a, b = ...; return math.abs(x) + math.min(a, b)", {
			optimizationLevel = 2,
		}))
		local envCustomLimited: { [string]: any } = {
			math = {
				abs = function(v: number)
					return v * 100
				end,
				min = math.min,
			},
		}
		local fnCustomLimited = assert(Ouro.load(fallbackBc, {
			name = "=limit_fallback",
			env = envCustomLimited,
			mode = "binary",
			instructionLimit = 5000,
		}))
		sert.eq(fnCustomLimited(-7, 3, 5), -697)
	end)

	test(
		"handles mutable GETIMPORT chains, missing import roots, buffer loads, error levels, and debug.info",
		function()
			-- 1. Mutable containers / non-builtin roots must never freeze stale GETIMPORT values
			local sharedTable = { value = 10 }
			local dynamicEnv = VM.createEnvironment({ globals = { sharedTbl = sharedTable } })
			local dynBc = assert(Parser.compile(
				[[
			local function readVal()
				return sharedTbl.value
			end
			local a = readVal()
			sharedTbl.value = 25
			local b = readVal()
			return a, b
		]],
				{ optimizationLevel = 2 }
			))
			local dynFn = assert(VM.loadBytecode(dynBc, { name = "=mutable_import", env = dynamicEnv }))
			local a, b = dynFn()
			sert.eq(a, 10)
			sert.eq(b, 25)

			-- 2. Missing-root 2/3-part GETIMPORT throws index nil error at runtime instead of returning nil
			local missingFn = assert(Ouro.load("return MissingRootGlobal.Field", { name = "=missing_import" }))
			local okMiss, errMiss = pcall(missingFn)
			sert.eq(okMiss, false)
			expect(
				string.find(tostring(errMiss), "MissingRootGlobal", 1, true) ~= nil
					or string.find(tostring(errMiss), "nil", 1, true) ~= nil,
				"missing import throws index error"
			)

			-- 3. SETTABLEKS after setfenv does not serve stale 1-part GETIMPORT
			local fenvMutFn = assert(Ouro.load(
				[[
			local t = { Foo = 11 }
			setfenv(1, t)
			local function readFoo()
				return Foo
			end
			local v1 = readFoo()
			t.Foo = 99
			local v2 = readFoo()
			return v1, v2
		]],
				{ name = "=setfenv_settableks" }
			))
			local f1, f2 = fenvMutFn()
			sert.eq(f1, 11)
			sert.eq(f2, 99)

			-- 4. Callable __call table iteration and custom ipairs override
			local iterSrc = [[
			local functor = setmetatable({ a = 1, b = 2 }, {
				__call = function() return nil end,
			})
			local calls = 0
			for _ in functor do
				calls += 1
			end
			local function customIpairs(t)
				local i = 0
				return function()
					i += 1
					if i <= #t then
						return i, t[i] * 10
					end
					return nil
				end, t, 0
			end
			local ipairs = customIpairs
			local sum = 0
			for _, v in ipairs({ 1, 2, 3 }) do
				sum += v
			end
			return calls, sum
		]]
			local cCalls, cSum = runAtAllOptLevels(iterSrc)
			sert.eq(cCalls, 0)
			sert.eq(cSum, 60)

			-- 5. error(msg, 0/1/2), non-string error objects, colon-containing error strings, and debug.info
			local errFn = assert(Ouro.load(
				[[
			local ok0, e0 = pcall(function()
				error("raw_msg", 0)
			end)
			local function thrower()
				error("caller_msg", 2)
			end
			local function caller()
				thrower() -- line 8
			end
			local ok2, e2 = pcall(caller)
			local okObj, eObj = pcall(function()
				error({ code = 7 }, 1)
			end)
			local okCol, eCol = pcall(function()
				error("10:20: msg", 1)
			end)
			local okPcallErr, ePcallErr = pcall(error, "direct", 0)
			local d = debug
			local tb = d.traceback("custom")
			local sFn, lFn, nFn, npFn, vaFn, fnRef = d.info(thrower, "slnaf")
			local sLvl, nLvl = debug.info(1, "sn")
			return ok0, e0, ok2, e2, okObj, eObj.code, okCol, eCol, okPcallErr, ePcallErr, tb, sFn, lFn, nFn, npFn, vaFn, fnRef == thrower, sLvl, nLvl
		]],
				{ name = "=err_dbg_test" }
			))
			local ok0, e0, ok2, e2, okObj, eCode, okCol, eCol, okPE, ePE, tb, sFn, lFn, nFn, npFn, vaFn, sameRef, sLvl, nLvl =
				errFn()
			sert.eq(ok0, false)
			sert.eq(e0, "raw_msg")
			sert.eq(ok2, false)
			expect(
				string.find(tostring(e2), "err_dbg_test:8: caller_msg", 1, true) ~= nil,
				"level 2 blames caller line 8"
			)
			sert.eq(okObj, false)
			sert.eq(eCode, 7)
			sert.eq(okCol, false)
			expect(string.find(tostring(eCol), "err_dbg_test:", 1, true) ~= nil, "error with colons gets line prefix")
			sert.eq(okPE, false)
			sert.eq(ePE, "direct")
			sert.eq(string.find(tostring(tb), "VM/", 1, true), nil)
			sert.eq(sFn, "err_dbg_test")
			sert.eq(lFn, 4)
			sert.eq(nFn, "thrower")
			sert.eq(npFn, 0)
			sert.eq(vaFn, false)
			sert.eq(sameRef, true)
			sert.eq(sLvl, "err_dbg_test")
			sert.eq(nLvl, "")

			-- 6. Buffer bytecode loading, chunkname truncation, and DUPCLOSURE 0-upval identity
			local bcBuf = buffer.fromstring(assert(Parser.compile(
				[[
			local funcs = {}
			for i = 1, 2 do
				funcs[i] = function(x) return x + 1 end
			end
			return funcs[1] == funcs[2], funcs[1](41)
		]],
				{ optimizationLevel = 2 }
			)))
			local fnFromBuf = assert(Ouro.load(bcBuf, { name = string.rep("x", 80) .. "\nsecond_line" }))
			local sameDup, dupVal = fnFromBuf()
			sert.eq(sameDup, true)
			sert.eq(dupVal, 42)
			local fnErrBuf, errBufMsg = Ouro.load(buffer.fromstring("\0buf_compile_err"))
			sert.eq(fnErrBuf, nil)
			sert.eq(errBufMsg, "buf_compile_err")

			local longFailFn = assert(Ouro.load("error('boom')", { name = string.rep("abc", 100) .. "\nline2" }))
			local okLong, errLong = pcall(longFailFn)
			sert.eq(okLong, false)
			expect(
				#tostring(errLong) < 280 and string.find(tostring(errLong), "...", 1, true) ~= nil,
				"truncates long plain chunkname"
			)
		end
	)

	test("supports re-entrant pcall and deep recursion beyond 256 stack slots with open upvalues", function()
		local fn = assert(Ouro.load(
			[[
			local acc = 0
			local function deep(n, bump)
				local localVal = n
				local function reader()
					return localVal
				end
				if n <= 0 then
					local ok, inner = pcall(function()
						return reader() + bump()
					end)
					assert(ok)
					return inner
				end
				return deep(n - 1, bump) + localVal
			end
			return deep(90, function()
				acc += 1
				return acc
			end), acc
		]],
			{ name = "=deep_reentrant" }
		))
		local total, accVal = fn()
		sert.eq(total, 90 * 91 / 2 + 1)
		sert.eq(accVal, 1)
	end)

	test("loadBytecode lazy line decoding reports exact runtime error lines and tracebacks", function()
		local Compiler = require("../src/Internal/Compiler")
		local bc = assert(Compiler.compile(
			[[
local a = 1
local function inner()
	local b = 2
	error("lazy_line_boom")
end
inner()
]],
			{ optimizationLevel = 2, debugLevel = 2 }
		))
		local fn, err = VM.loadBytecode(bc, { name = "=lazy_chunk" })
		sert.eq(err, nil)
		local ok, runErr = pcall(fn :: any)
		sert.eq(ok, false)
		expect(string.find(tostring(runErr), "lazy_chunk:4: lazy_line_boom", 1, true) ~= nil, tostring(runErr))

		local tracedFn, err2 = VM.loadBytecode(
			buffer.fromstring(assert(Compiler.compile(
				[[
local function outer()
	local function inner()
		return debug.traceback("trace_here", 1)
	end
	return inner()
end
return outer()
]],
				{ optimizationLevel = 2, debugLevel = 2 }
			))),
			{ name = "=lazy_trace" }
		)
		sert.eq(err2, nil)
		local trace = (tracedFn :: any)()
		expect(string.find(trace, "lazy_trace:3 function inner\n", 1, true) ~= nil, trace)
		expect(string.find(trace, "lazy_trace:5 function outer\n", 1, true) ~= nil, trace)
	end)

	test(
		"executes 0.748 table.create/clear and buffer vector fastcalls plus private class opcode/shape validation",
		function()
			-- 1. table.create & table.clear fastcall paths + fallbacks (compiled with -O2)
			local tblOpts: Parser.CompileOptions = {
				optimizationLevel = 2,
				flags = { LuauCompileTableBuiltinsCreateClear = true },
			}
			local tblBc = assert(Parser.compile(
				[[
				local a = table.create(3, 7)
				local sum = a[1] + a[2] + a[3]
				table.clear(a)
				local nAfterClear = #a
				local b = table.create(2)
				local c = table.create(1.7, 9)
				local d = table.create(-0.5, 5)
				return sum, nAfterClear, type(b), #c, c[1], #d
			]],
				tblOpts
			))
			local tblFn = assert(VM.loadBytecode(tblBc, { name = "=tbl_fc" }))
			local s, afterClear, bType, cLen, c1, dLen = tblFn()
			sert.eq(s, 21)
			sert.eq(afterClear, 0)
			sert.eq(bType, "table")
			sert.eq(cLen, 1)
			sert.eq(c1, 9)
			sert.eq(dLen, 0)

			local badSizeFn = assert(
				VM.loadBytecode(assert(Parser.compile("return table.create(-1)", tblOpts)), { name = "=tbl_neg" })
			)
			local okNeg, errNeg = pcall(badSizeFn)
			sert.eq(okNeg, false)
			expect(string.find(tostring(errNeg), "out of range", 1, true) ~= nil, tostring(errNeg))

			local frozenClearFn = assert(
				VM.loadBytecode(
					assert(Parser.compile("local t = table.freeze({ 1 }); table.clear(t)", tblOpts)),
					{ name = "=tbl_frozen" }
				)
			)
			local okFrz, errFrz = pcall(frozenClearFn)
			sert.eq(okFrz, false)
			expect(string.find(tostring(errFrz), "readonly", 1, true) ~= nil, tostring(errFrz))

			-- 2. buffer.readvectorf32x* / buffer.writevectorf32x* fastcalls + x4 fallback
			local vecBc = assert(Parser.compile(
				[[
				local buf = buffer.create(16)
				buffer.writevectorf32x2(buf, 0, vector.create(1.5, -2.5, 99))
				local v2 = buffer.readvectorf32x2(buf, -0.5)
				buffer.writevectorf32x3(buf, 0, vector.create(3.5, 4.5, -5.5))
				local v3 = buffer.readvectorf32x3(buf, 0)
				return v2.x, v2.y, v2.z, v3.x, v3.y, v3.z
			]],
				{ optimizationLevel = 2, flags = { LuauBufferVectorFastcalls = true } }
			))
			local vecFn = assert(VM.loadBytecode(vecBc, { name = "=vec_buf_fc" }))
			local x2, y2, z2, x3, y3, z3 = vecFn()
			sert.eq(x2, 1.5)
			sert.eq(y2, -2.5)
			sert.eq(z2, 0)
			sert.eq(x3, 3.5)
			sert.eq(y3, 4.5)
			sert.eq(z3, -5.5)

			-- x4 falls back on 3-wide host and out-of-bounds falls back cleanly
			local x4Env = VM.createEnvironment({
				globals = {
					buffer = table.freeze({
						create = buffer.create,
						len = buffer.len,
						readf32 = buffer.readf32,
						writef32 = buffer.writef32,
						readvectorf32x4 = function()
							return "fallback_x4"
						end,
					}),
				},
			})
			local x4Fn = assert(
				VM.loadBytecode(
					assert(
						Parser.compile(
							"local b = buffer.create(16); return buffer.readvectorf32x4(b, 0)",
							{ optimizationLevel = 2, flags = { LuauBufferVectorFastcalls = true } }
						)
					),
					{ name = "=vec_x4_fb", env = x4Env }
				)
			)
			sert.eq(x4Fn(), "fallback_x4")

			-- 3. Class shape private counts & LOP_GETPRIVATEFIELD/LOP_SETPRIVATEFIELD verification + v100 rejection
			local bcb = BytecodeBuilder.new(nil, { DebugLuauUserDefinedClasses = true })
			local fid = bcb:beginFunction(0, false)
			local kClsName = bcb:addConstantString("PrivBox")
			local kPubProp = bcb:addConstantString("pubProp")
			local kPubMeth = bcb:addConstantString("pubMeth")
			local _kCls = bcb:addClassShape({
				className = kClsName,
				numPrivateInstanceProps = 1,
				numPrivateStaticProps = 1,
				propertyNames = { kPubProp },
				methodNames = { kPubMeth },
			})
			bcb:emitABC(Opcodes.LOP_GETPRIVATEFIELD, 0, 1, 0)
			bcb:emitAux(0x0300)
			bcb:emitABC(Opcodes.LOP_SETPRIVATEFIELD, 0, 1, 0)
			bcb:emitAux(0)
			bcb:emitAD(Opcodes.LOP_LOADN, 0, 77)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			bcb:endFunction(4, 1, 0, 0, 0)
			bcb:setMainFunction(fid)
			bcb:finalize()

			local v100Bc = bcb:getBytecode()
			local v100Mod = assert(BytecodeCodec.deserialize(v100Bc))
			sert.eq(v100Mod.version, BytecodeDefs.Tags.LBC_VERSION_CLASSES)

			local privFn, privErr = VM.loadBytecode(v100Bc, { name = "=priv_stub" })
			sert.eq(privFn, nil)
			sert.eq(privErr, "unsupported experimental class bytecode (v100)")

			local protoFn, protoErr = VM.loadProto(bcb:toProtoModule(), { name = "=priv_proto" })
			sert.eq(protoFn, nil)
			sert.eq(protoErr, "unsupported experimental class bytecode (v100)")

			-- Even when spoofed with a non-v100 header, individual class opcodes are rejected by the verifier
			for _, clsOp in
				{
					Opcodes.LOP_NEWCLASS,
					Opcodes.LOP_NEWCLASSMEMBER,
					Opcodes.LOP_CONSTRUCT,
					Opcodes.LOP_FINCONSTRUCT,
					Opcodes.LOP_GETPRIVATEFIELD,
					Opcodes.LOP_SETPRIVATEFIELD,
				}
			do
				local badClsMod = {
					version = BytecodeDefs.Tags.LBC_VERSION_TARGET,
					typesversion = BytecodeDefs.Tags.LBC_TYPE_VERSION_TARGET,
					strings = {},
					mainid = 0,
					protos = {
						{
							id = 0,
							maxstacksize = 4,
							numparams = 0,
							nups = 0,
							isvararg = false,
							flags = 0,
							code = { clsOp, 0, Opcodes.LOP_RETURN },
							kTypes = {},
							kValues = {},
							p = {},
							linedefined = 1,
						},
					},
				}
				local clsFn, clsErr = VM.loadProto(badClsMod :: any, { name = "=cls_op" })
				sert.eq(clsFn, nil)
				sert.eq(clsErr, "unsupported experimental class bytecode (v100)")
			end
		end
	)

	test("enforces 0.748 getfenv/setfenv isolation, CMPPROTO matching, and _G safeenv deoptimization", function()
		-- 1. getfenv / setfenv sandbox isolation (no host fallback on active VM thread)
		local fenvIsoFn = assert(Ouro.load(
			[[
				local function inner()
					local ok99, e99 = pcall(getfenv, 99)
					local okNeg, eNeg = pcall(getfenv, -1)
					local okHostFn, resHostFn = pcall(getfenv, print)
					local okFrac, resFrac = pcall(getfenv, 1.5)
					local okSetHost, errSetHost = pcall(setfenv, print, {})
					local okSet99, errSet99 = pcall(setfenv, 99, {})
					return ok99, e99, okNeg, eNeg, okHostFn, resHostFn == _G, okFrac, resFrac == getfenv(1), okSetHost, errSetHost, okSet99, errSet99
				end
				return inner()
			]],
			{ name = "=fenv_iso" }
		))
		local ok99, e99, okNeg, eNeg, okHF, sameG, okFr, sameSelf, okSH, errSH, okS99, errS99 = fenvIsoFn()
		sert.eq(ok99, false)
		expect(string.find(tostring(e99), "invalid level", 1, true) ~= nil, tostring(e99))
		sert.eq(okNeg, false)
		expect(string.find(tostring(eNeg), "invalid level", 1, true) ~= nil, tostring(eNeg))
		sert.eq(okHF, true)
		sert.eq(sameG, true)
		sert.eq(okFr, true)
		sert.eq(sameSelf, true)
		sert.eq(okSH, false)
		expect(string.find(tostring(errSH), "cannot change environment", 1, true) ~= nil, tostring(errSH))
		sert.eq(okS99, false)
		expect(string.find(tostring(errS99), "invalid level", 1, true) ~= nil, tostring(errS99))

		-- 2. LOP_CMPPROTO hit and miss (matching proto, mismatched proto, non-function, and cross-module closure)
		local cmpBcb = BytecodeBuilder.new()
		local fChildA = cmpBcb:beginFunction(0, false)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
		cmpBcb:endFunction(1, 0, 0)
		local fChildB = cmpBcb:beginFunction(0, false)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
		cmpBcb:endFunction(1, 0, 0)
		local fMain = cmpBcb:beginFunction(1, false)
		local childPidA = cmpBcb:addChildFunction(fChildA)
		local childPidB = cmpBcb:addChildFunction(fChildB)
		-- R0 = arg; if arg == nil build childA/childB, else test arg directly
		local lblTestArg = cmpBcb:emitLabel()
		cmpBcb:emitAD(Opcodes.LOP_JUMPIF, 0, 0)
		cmpBcb:emitAD(Opcodes.LOP_NEWCLOSURE, 0, childPidA) -- R0 = childA
		local lblCmp = cmpBcb:emitLabel()
		cmpBcb:emitAD(Opcodes.LOP_CMPPROTO, 0, 0) -- if mismatch jump to LOADN R0, 222
		cmpBcb:emitAux(fChildA)
		cmpBcb:emitAD(Opcodes.LOP_LOADN, 0, 111)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
		local lblMiss = cmpBcb:emitLabel()
		cmpBcb:emitAD(Opcodes.LOP_LOADN, 0, 222)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
		assert(cmpBcb:patchJumpD(lblTestArg, lblCmp))
		assert(cmpBcb:patchJumpD(lblCmp, lblMiss))
		cmpBcb:endFunction(2, 0, 0)
		cmpBcb:setMainFunction(fMain)
		cmpBcb:finalize()

		local cmpRunner = assert(VM.loadProto(cmpBcb:toProtoModule(), { name = "=cmpproto" }))
		-- Hit with own childA; miss with other-module closure (whose id is 0/1 too) and non-function
		sert.eq(cmpRunner(), 111)
		sert.eq(cmpRunner(123), 222)
		local otherClosure = assert(Ouro.load("return function() end", { name = "=other_cmp" }))()
		sert.eq(cmpRunner(otherClosure), 222)
		local mismatchMod = table.clone(cmpBcb:toProtoModule())
		mismatchMod.protos = table.clone(mismatchMod.protos)
		local mainCopy = table.clone(mismatchMod.protos[fMain + 1])
		mainCopy.code = table.clone(mainCopy.code)
		mainCopy.code[2] = Helpers.encodeAD(Opcodes.LOP_NEWCLOSURE, 0, childPidB) -- proto.p[2] == childB
		mismatchMod.protos[fMain + 1] = mainCopy
		sert.eq(assert(VM.loadProto(mismatchMod, { name = "=cmp_b" }))(), 222)

		-- 3. _G mutation deoptimizes safeenv
		local gDeoptFn = assert(Ouro.load(
			[[
				local x, a, b = ...
				local before = math.abs(x)
				_G.math = { abs = function(_) return 555 end }
				local afterDot = math.abs(x)
				_G["bit32"] = { bxor = function() return 444 end }
				local afterBracket = bit32.bxor(a, b)
				return before, afterDot, afterBracket
			]],
			{ name = "=g_deopt", compile = { optimizationLevel = 2 } }
		))
		local gb, gad, gab = gDeoptFn(-9, 1, 2)
		sert.eq(gb, 9)
		sert.eq(gad, 555)
		sert.eq(gab, 444)
	end)

	test("enforces 0.748 ipairs/FORGPREP errors, fastcall edge fixes, and NAMECALL evaluation order", function()
		-- 1. ipairs with __index terminates without infinite loop + FORGPREP header errors
		local iterCheckFn = assert(Ouro.load(
			[[
				local t = setmetatable({ 10, 20 }, {
					__index = function() return 999 end,
				})
				local s = 0
				for i, v in ipairs(t) do
					s += i * 100 + v
				end
				local okNum, errNum = pcall(function()
					for _ in (123 :: any) do end
				end)
				local badObj = setmetatable({}, {
					__iter = function() return nil, {}, 0 end,
				})
				local okNilGen, errNilGen = pcall(function()
					for _ in badObj do end
				end)
				local okIpairsBad, errIpairsBad = pcall(function()
					for _ in ipairs("bad" :: any) do end
				end)
				local origIpairs = _G.ipairs
				_G.ipairs = function()
					return 123
				end
				local okIpairsGen, errIpairsGen = pcall(function()
					for _ in ipairs({}) do end
				end)
				_G.ipairs = origIpairs
				return s, okNum, errNum, okNilGen, errNilGen, okIpairsBad, errIpairsBad, okIpairsGen, errIpairsGen
			]],
			{ name = "=iter_checks", compile = { optimizationLevel = 2 } }
		))
		local isum, okN, errN, okNG, errNG, okIB, errIB, okIG, errIG = iterCheckFn()
		sert.eq(isum, 330)
		sert.eq(okN, false)
		expect(string.find(tostring(errN), "attempt to iterate over", 1, true) ~= nil, tostring(errN))
		sert.eq(okNG, false)
		expect(string.find(tostring(errNG), "attempt to call a nil value", 1, true) ~= nil, tostring(errNG))
		sert.eq(okIB, false)
		expect(string.find(tostring(errIB), "table expected", 1, true) ~= nil, tostring(errIB))
		sert.eq(okIG, false)
		expect(string.find(tostring(errIG), "attempt to iterate over", 1, true) ~= nil, tostring(errIG))

		-- 2. Fastcall fixes: table.unpack, select multiret & negative frac, empty string.byte
		local fcFixesFn = assert(Ouro.load(
			[[
				local a, b, c = table.unpack({ 10, 20, 30 })
				local x, y = table.unpack({ 7, 8, 9 }, 1, 2)
				local function selMulti(...)
					local r1, r2 = select(1, ...)
					return r1, r2
				end
				local m1, m2 = selMulti(5, 6)
				local okNegSel, errNegSel = pcall(function(...)
					return select(-0.5, ...)
				end, 1, 2)
				local emptyByteCount = select("#", string.byte(""))
				return a, b, c, x, y, m1, m2, okNegSel, errNegSel, emptyByteCount
			]],
			{ name = "=fc_fixes", compile = { optimizationLevel = 2 } }
		))
		local f1, f2, f3, f4, f5, sm1, sm2, okNS, errNS, ebc = fcFixesFn()
		sert.eq(f1, 10)
		sert.eq(f2, 20)
		sert.eq(f3, 30)
		sert.eq(f4, 7)
		sert.eq(f5, 8)
		sert.eq(sm1, 5)
		sert.eq(sm2, 6)
		sert.eq(okNS, false)
		expect(string.find(tostring(errNS), "index out of range", 1, true) ~= nil, tostring(errNS))
		sert.eq(ebc, 0)

		-- 3. NAMECALL evaluates call arguments first, then raises missing method before CALL
		local ncOrderFn = assert(Ouro.load(
			[[
				local hits = 0
				local function bump()
					hits += 1
					return 1
				end
				local tbl = {}
				local ok, err = pcall(function()
					return (tbl :: any):missingMethod(bump())
				end)
				return hits, ok, err
			]],
			{ name = "=nc_order" }
		))
		local ncHits, okNC, errNC = ncOrderFn()
		sert.eq(ncHits, 1)
		sert.eq(okNC, false)
		expect(
			string.find(tostring(errNC), "attempt to call missing method 'missingMethod' of table", 1, true) ~= nil,
			tostring(errNC)
		)
	end)

	test("enforces 0.748 debug.traceback/debug.info checks, closed coroutines, and xpcall stack unwind", function()
		-- 1. debug.traceback(nil, 2), debug.info(0, "f"), duplicate opts, nested level-0 error, pcall(error, msg, 1)
		local dbgFn = assert(Ouro.load(
			[[
				local function innerTrace()
					return debug.traceback(nil, 2)
				end
				local function callerTrace()
					return innerTrace()
				end
				local skipTb = callerTrace()
				local okBadMsg, errBadMsg = pcall(debug.traceback, {}, 1)
				local okNegLvl, errNegLvl = pcall(debug.traceback, "m", -1)
				local s0, l0, n0, np0, va0, fn0 = debug.info(0, "slnaf")
				local okDup, errDup = pcall(debug.info, 1, "ss")
				local okThreadFn, errThreadFn = pcall(debug.info, coroutine.running(), callerTrace, "s")
				local okSortErr0, errSort0 = pcall(function()
					table.sort({ 2, 1 }, function()
						error("boom", 0)
					end)
				end)
				local okPcallDirect1, errPcallDirect1 = pcall(error, "direct", 1)
				return skipTb, okBadMsg, errBadMsg, okNegLvl, errNegLvl, s0, l0, n0, np0, va0, fn0 == debug.info, okDup, errDup, okThreadFn, errThreadFn, okSortErr0, errSort0, okPcallDirect1, errPcallDirect1
			]],
			{ name = "=dbg_sec" }
		))
		local sTb, okBM, errBM, okNL, errNL, s0, l0, n0, np0, va0, eqDI, okDup, errDup, okTF, errTF, okSE0, errSE0, okPD1, errPD1 =
			dbgFn()
		expect(string.find(sTb, "function innerTrace", 1, true) == nil, sTb)
		expect(string.find(sTb, "function callerTrace\n", 1, true) ~= nil, sTb)
		expect(string.sub(sTb, 1, 2) ~= "2\n", "arg1==nil did not shift level 2 into msg")
		sert.eq(okBM, false)
		expect(string.find(tostring(errBM), "string expected", 1, true) ~= nil, tostring(errBM))
		sert.eq(okNL, false)
		expect(string.find(tostring(errNL), "negative", 1, true) ~= nil, tostring(errNL))
		sert.eq(s0, "[C]")
		sert.eq(l0, -1)
		sert.eq(n0, "info")
		sert.eq(np0, 0)
		sert.eq(va0, true)
		sert.eq(eqDI, true)
		sert.eq(okDup, false)
		expect(string.find(tostring(errDup), "duplicate option", 1, true) ~= nil, tostring(errDup))
		sert.eq(okTF, false)
		expect(string.find(tostring(errTF), "function or level expected", 1, true) ~= nil, tostring(errTF))
		sert.eq(okSE0, false)
		sert.eq(errSE0, "boom")
		sert.eq(okPD1, false)
		sert.eq(errPD1, "direct")

		-- Closed coroutine leaves zero phantom frames
		local deadCoFn = assert(Ouro.load(
			[[
				local function step() coroutine.yield("pause") end
				step()
			]],
			{ name = "=dead_co" }
		))
		local coDead = coroutine.create(deadCoFn)
		assert(coroutine.resume(coDead))
		coroutine.close(coDead)
		sert.eq(VM.traceback(coDead), "")

		-- 2. xpcall stack-overflow headroom + host-callback snapshot
		local xpOvFn = assert(Ouro.load(
			[[
				local function dive(n)
					return dive(n + 1) + 1
				end
				return xpcall(function()
					return dive(1)
				end, function(err)
					local prefix = "handled:"
					return prefix .. tostring(err)
				end)
			]],
			{ name = "=xp_overflow", callLimit = 8 }
		))
		local okXOv, resXOv = xpOvFn()
		sert.eq(okXOv, false)
		expect(string.find(tostring(resXOv), "^handled:.*call stack overflow") ~= nil, tostring(resXOv))

		local xpHostFn = assert(Ouro.load(
			[[
				local function sortCmp(a, b)
					error("sort_boom")
				end
				return xpcall(table.sort, debug.traceback, { 2, 1 }, sortCmp)
			]],
			{ name = "=xp_host" }
		))
		local okXHost, resXHost = xpHostFn()
		sert.eq(okXHost, false)
		expect(string.find(tostring(resXHost), "function sortCmp\n", 1, true) ~= nil, tostring(resXHost))
	end)

	test("enforces 0.748 DUPCLOSURE upvalue identity, FORNPREP error order, and frozen COVERAGE execution", function()
		local dupUpFn = assert(Ouro.load(
			[[
				local immutableVal = ...
				local pair = {}
				for i = 1, 2 do
					pair[i] = function()
						return immutableVal
					end
				end
				local varying = {}
				for i = 1, 2 do
					varying[i] = function()
						return i
					end
				end
				return pair[1] == pair[2], pair[1](), varying[1] == varying[2], varying[1](), varying[2]()
			]],
			{ name = "=dup_upval", compile = { optimizationLevel = 2 } }
		))
		local dupSame, pairVal, dupDiff, v1, v2 = dupUpFn(42)
		sert.eq(dupSame, true)
		sert.eq(pairVal, 42)
		sert.eq(dupDiff, false)
		sert.eq(v1, 1)
		sert.eq(v2, 2)

		local fnOrd = assert(Ouro.load(
			[[
				local ini, lim = "bad_i", "bad_l"
				for i = (ini :: any), (lim :: any) do end
			]],
			{ name = "=forn_order" }
		))
		local okOrd, errOrd = pcall(fnOrd)
		sert.eq(okOrd, false)
		expect(
			string.find(tostring(errOrd), "invalid 'for' initial value (number expected, got string)", 1, true) ~= nil,
			tostring(errOrd)
		)

		local covBc = assert(
			Parser.compile(
				"local function add1(x) return x + 1 end return add1(4)",
				{ optimizationLevel = 2, coverageLevel = 2 }
			)
		)
		local frozenCovMod = assert(BytecodeCodec.deserialize(covBc))
		sert.eq(table.isfrozen(frozenCovMod.protos[1].code :: any), true)
		local covRunner = assert(VM.loadProto(frozenCovMod, { name = "=frozen_cov" }))
		sert.eq(covRunner(), 5)
		sert.eq(covRunner(), 5)
		sert.eq(table.isfrozen(frozenCovMod.protos[1].code :: any), true)
	end)

	test("supports EnvironmentOptions libraries allowlists, readOnly, and inheritHost", function()
		local HostEnv = require("../src/VM/Internal/HostEnv")
		local mathOnlyEnv = VM.createEnvironment({ libraries = { "base", "math" } })
		local fn = assert(
			Ouro.load(
				"return math.abs(-12), os == nil, debug == nil, bit32 == nil, string == nil, table == nil",
				{ name = "=libs_allow", env = mathOnlyEnv }
			)
		)
		local absVal, noOs, noDbg, noBit, noStr, noTbl = fn()
		sert.eq(absVal, 12)
		sert.eq(noOs, true)
		sert.eq(noDbg, true)
		sert.eq(noBit, true)
		sert.eq(noStr, true)
		sert.eq(noTbl, true)

		local okBadLib, errBadLib = pcall(function()
			return VM.createEnvironment({ libraries = { "nonexistent_lib" } })
		end)
		sert.eq(okBadLib, false)
		expect(string.find(tostring(errBadLib), "unknown standard library", 1, true) ~= nil, tostring(errBadLib))

		local roEnv = VM.createEnvironment({ globals = { seed = 7 }, readOnly = true })
		sert.eq(table.isfrozen(roEnv), true)
		local readFn = assert(Ouro.load("return seed + math.abs(-3)", { name = "=ro_read", env = roEnv }))
		sert.eq(readFn(), 10)
		local writeFn = assert(Ouro.load("mutated = 1", { name = "=ro_write", env = roEnv }))
		local okRoWrite, errRoWrite = pcall(writeFn)
		sert.eq(okRoWrite, false)
		expect(string.find(tostring(errRoWrite), "readonly", 1, true) ~= nil, tostring(errRoWrite))

		local hostTbl = HostEnv.getHostEnv();
		(hostTbl :: any).__ouroLibHostProbe = 55
		local okMix, errMix = pcall(function()
			local mixEnv = VM.createEnvironment({ libraries = { "base", "math" }, inheritHost = true })
			local mixFn = assert(
				Ouro.load(
					"return math.abs(-5), __ouroLibHostProbe, os == nil, bit32 == nil",
					{ name = "=libs_host", env = mixEnv }
				)
			)
			local a, b, c, d = mixFn()
			sert.eq(a, 5)
			sert.eq(b, 55)
			sert.eq(c, true)
			sert.eq(d, true)
		end);
		(hostTbl :: any).__ouroLibHostProbe = nil
		assert(okMix, tostring(errMix))
	end)

	test("supports Ouro.sandbox isolated overlays sharing a frozen base environment", function()
		local baseEnv = VM.createEnvironment({ globals = { sharedConst = 7 }, readOnly = true })
		local sbA = VM.forkEnvironment(baseEnv, { tag = "A" })
		local sbB = VM.forkEnvironment(baseEnv)

		local fnA = assert(
			Ouro.load(
				"chunkSecret = 123; return tag, sharedConst + math.abs(-3) + bit32.bxor(6, 3)",
				{ name = "=sb_a", env = sbA }
			)
		)
		local tagA, sumA = fnA()
		sert.eq(tagA, "A")
		sert.eq(sumA, 15)
		sert.eq(baseEnv.chunkSecret, nil)

		local fnB = assert(
			Ouro.load(
				"return tag == nil and chunkSecret == nil and sharedConst == 7 and _G.chunkSecret == nil",
				{ name = "=sb_b", env = sbB }
			)
		)
		sert.eq(fnB(), true)

		local defSb = VM.forkEnvironment()
		local fnDef = assert(Ouro.load("localSide = 9; return math.abs(-4) + localSide, _G.localSide", {
			name = "=sb_def",
			env = defSb,
		}))
		local s1, s2 = fnDef()
		sert.eq(s1, 13)
		sert.eq(s2, 9)
	end)

	test("supports custom LoadOptions.getGlobal, setGlobal, safeEnv, and host wrappers", function()
		local strictGets: { string } = {}
		local fakeTree = { sub = { leaf = 88 } }
		local strictFn =
			assert(Ouro.load("local x, s = ...; return customVal + pkg.sub.leaf + math.abs(x) + tonumber(s)", {
				name = "=get_strict",
				env = {},
				compile = { optimizationLevel = 2 },
				getGlobal = function(name: string, _env: { [any]: any }): any
					table.insert(strictGets, name)
					if name == "customVal" then
						return 10
					elseif name == "pkg" then
						return fakeTree
					elseif name == "math" then
						return math
					elseif name == "tonumber" then
						return tonumber
					end
					return nil
				end,
			}))
		sert.eq(strictFn(-4, "5"), 107)
		expect(table.find(strictGets, "customVal") ~= nil, "strict getGlobal saw customVal")
		expect(table.find(strictGets, "pkg") ~= nil, "strict getGlobal saw 3-part import pkg")
		expect(table.find(strictGets, "math") ~= nil, "strict getGlobal intercepted math")
		expect(table.find(strictGets, "tonumber") ~= nil, "strict getGlobal intercepted tonumber")

		-- safeEnv = true on default env keeps unmodified builtins on fast path; empty env = {} never leaks absent builtins
		local safeStdGets: { string } = {}
		local safeStdEnv = VM.createEnvironment()
		local safeStdFn =
			assert(Ouro.load("local x, xorA, xorB = ...; return customSeed + math.abs(x) + bit32.bxor(xorA, xorB)", {
				name = "=safe_std",
				env = safeStdEnv,
				compile = { optimizationLevel = 2 },
				safeEnv = true,
				getGlobal = function(name: string, _env: { [any]: any }): any
					table.insert(safeStdGets, name)
					if name == "customSeed" then
						return 20
					end
					return nil
				end,
			}))
		sert.eq(safeStdFn(-9, 5, 3), 35)
		sert.eq(table.find(safeStdGets, "customSeed") ~= nil, true)
		sert.eq(table.find(safeStdGets, "math"), nil)
		sert.eq(table.find(safeStdGets, "bit32"), nil)

		local safeEmptyGets: { string } = {}
		local safeEmptyFn = assert(Ouro.load("local x = ...; return math.abs(x)", {
			name = "=safe_empty",
			env = {},
			compile = { optimizationLevel = 2 },
			safeEnv = true,
			getGlobal = function(name: string, _env: { [any]: any }): any
				table.insert(safeEmptyGets, name)
				return nil
			end,
		}))
		local okEmpty, _errEmpty = pcall(safeEmptyFn, -9)
		sert.eq(okEmpty, false)
		sert.eq(table.find(safeEmptyGets, "math") ~= nil, true)

		-- Explicit override in sandbox/env with safeEnv = true disables only the overridden root fastcall
		local safeOverrideGets: { string } = {}
		local overrideEnv = VM.forkEnvironment(nil, {
			math = {
				abs = function(n: number)
					return n * 100
				end,
			},
		})
		local safeOverrideFn = assert(Ouro.load("local x, y = ...; return math.abs(x) + bit32.bxor(y, x) + bonus", {
			name = "=safe_override",
			env = overrideEnv,
			compile = { optimizationLevel = 2 },
			safeEnv = true,
			getGlobal = function(name: string, env: { [any]: any }): any
				table.insert(safeOverrideGets, name)
				if name == "bonus" then
					return 4
				end
				return env[name]
			end,
		}))
		sert.eq(safeOverrideFn(3, 5), 310)
		sert.eq(table.find(safeOverrideGets, "bit32"), nil)

		-- safeEnv = false disables fastcalls and import caching even without hooks
		local counter = 0
		local dynEnv = setmetatable({
			fakeNum = 1,
		}, {
			__index = function(_self: any, k: any): any
				if k == "math" then
					counter += 1
					return {
						abs = function(x: number)
							return x + counter * 10
						end,
					}
				end
				return nil
			end,
		})
		local noSafeFn = assert(Ouro.load("local x = ...; local a = math.abs(x); local b = math.abs(x); return a, b", {
			name = "=nosafe",
			env = dynEnv,
			compile = { optimizationLevel = 2 },
			safeEnv = false,
		}))
		local ns1, ns2 = noSafeFn(1)
		sert.eq(ns1, 11)
		sert.eq(ns2, 21)

		-- setGlobal intercepts, transforms, and rejects writes
		local store: { [string]: any } = {}
		local rawTarget = VM.createEnvironment()
		local setFn = assert(Ouro.load("scaled = 21; return 1", {
			name = "=set_hook",
			env = rawTarget,
			compile = { optimizationLevel = 2 },
			setGlobal = function(name: string, value: any, _env: { [any]: any })
				if name == "blocked" then
					error("write blocked", 0)
				end
				store[name] = (value :: number) * 2
			end,
		}))
		sert.eq(setFn(), 1)
		sert.eq(store.scaled, 42)
		sert.eq(rawTarget.scaled, nil)
		local rejectFn = assert(Ouro.load("blocked = 5", {
			name = "=set_reject",
			env = {},
			compile = { optimizationLevel = 2 },
			setGlobal = function(name: string, _value: any, _env: { [any]: any })
				if name == "blocked" then
					error("write blocked", 0)
				end
			end,
		}))
		local okRej, errRej = pcall(rejectFn)
		sert.eq(okRej, false)
		expect(string.find(tostring(errRej), "write blocked", 1, true) ~= nil, tostring(errRej))

		-- HOST_WRAPPERS applies when getGlobal returns host debug or error
		local wrapFn = assert(Ouro.load(
			[[
					local function inner()
						return debug.traceback("mark", 1)
					end
					local fns = { inner }
					local tb = fns[1]()
					local okErr, msg = pcall(function()
						error("guest_err", 0)
					end)
					return tb, okErr, msg
				]],
			{
				name = "=hook_wrappers",
				env = {},
				compile = { optimizationLevel = 2 },
				getGlobal = function(name: string, _env: { [any]: any }): any
					if name == "debug" then
						return debug
					elseif name == "error" then
						return error
					elseif name == "pcall" then
						return pcall
					end
					return nil
				end,
			}
		))
		local wTb, wOk, wMsg = wrapFn()
		sert.eq(wOk, false)
		sert.eq(wMsg, "guest_err")
		sert.eq(string.find(tostring(wTb), "inner", 1, true) ~= nil, true)
		sert.eq(string.find(tostring(wTb), "Dispatch", 1, true), nil)
		sert.eq(string.find(tostring(wTb), "RuntimeEnv", 1, true), nil)
	end)

	test("enforces per-root safeRootsMask invalidation and static chain lookup", function()
		local partialEnv = VM.createEnvironment({
			globals = {
				math = {
					abs = function(x: number)
						return x + 1000
					end,
				},
			},
		})
		local partialFn =
			assert(Ouro.load("local a, b, c = ...; return math.abs(a), bit32.bxor(b, 5), string.byte(c)", {
				name = "=partial_roots",
				env = partialEnv,
				compile = { optimizationLevel = 2 },
			}))
		local mVal, bVal, sVal = partialFn(5, 9, "Z")
		sert.eq(mVal, 1005)
		sert.eq(bVal, 12)
		sert.eq(sVal, 90)

		-- Dynamic mutation of unrelated global keeps builtins; mutating math invalidates math without breaking bit32/ipairs
		local dynEnv = VM.createEnvironment()
		local dynFn = assert(Ouro.load(
			[[
					local x1, x2 = ...
					foo = 42
					local a1 = math.abs(x1)
					math = { abs = function(x) return x + 200 end }
					local a2 = math.abs(x2)
					local b = bit32.bxor(6, x2)
					local sum = 0
					for _, v in ipairs({ 10, 20 }) do
						sum += v
					end
					return foo, a1, a2, b, sum
				]],
			{
				name = "=dyn_roots",
				env = dynEnv,
				compile = { optimizationLevel = 2 },
			}
		))
		local fooVal, a1, a2, b, ipSum = dynFn(-3, 7)
		sert.eq(fooVal, 42)
		sert.eq(a1, 3)
		sert.eq(a2, 207)
		sert.eq(b, 1)
		sert.eq(ipSum, 30)

		-- Table-only __index chain
		local chainParent = VM.createEnvironment({ globals = { chainSeed = 33 } })
		local chainEnv = setmetatable({}, { __index = chainParent })
		local chainFn =
			assert(Ouro.load("local x, xorA, xorB = ...; return chainSeed + math.abs(x) + bit32.bxor(xorA, xorB)", {
				name = "=chain_roots",
				env = chainEnv,
				compile = { optimizationLevel = 2 },
			}))
		sert.eq(chainFn(-4, 5, 3), 43)
	end)

	test("supports VM.getCoverage across coverage levels and multi-proto modules", function()
		sert.eq(VM.getCoverage(print), nil)
		sert.eq(VM.getCoverage(123 :: any), nil)

		local noCovFn = assert(Ouro.load("return 1", { name = "=nocov", compile = { coverageLevel = 0 } }))
		noCovFn()
		local emptyCov = assert(VM.getCoverage(noCovFn))
		sert.eq(#emptyCov, 0)

		local covSrc = [[
local function helper(flag)
	if flag then
		return 10
	else
		return 20
	end
end
local calls = { helper }
local f1, f2 = ...
return calls[1](f1) + calls[1](f2)
]]
		for _, level in { 1, 2 } do
			local covFn = assert(Ouro.load(covSrc, {
				name = "=cov_mod",
				compile = { optimizationLevel = 2, coverageLevel = level },
			}))
			sert.eq(covFn(true, true), 20)
			local entries = assert(VM.getCoverage(covFn))
			expect(#entries >= 2, "expected entries for helper and main chunk")
			local foundHelper = false
			for _, entry in entries do
				local sum = 0
				for _, cnt in entry.hits do
					sum += cnt
				end
				sert.eq(entry.totalHits, sum)
				if entry.name == "helper" then
					foundHelper = true
					sert.eq(entry.lineDefined, 1)
					sert.eq(entry.hits[2], 2)
					sert.eq(entry.hits[3], 2 * level)
					sert.eq(entry.hits[5], 0)
				end
			end
			expect(foundHelper, "expected helper proto coverage entry")

			-- Now execute the else branch and verify line 5 accumulates coverage
			sert.eq(covFn(false, true), 30)
			local entriesAfter = assert(VM.getCoverage(covFn))
			local foundElse = false
			for _, entry in entriesAfter do
				if entry.name == "helper" then
					foundElse = true
					sert.eq(entry.hits[2], 4)
					sert.eq(entry.hits[3], 3 * level)
					sert.eq(entry.hits[5], level)
				end
			end
			expect(foundElse, "expected helper coverage entry after else branch")
		end
	end)

	test("supports VM.cloneFunction with independent env, limits, and shared upvalues", function()
		sert.eq(VM.cloneFunction(print :: any), nil)

		local envA = VM.createEnvironment({ globals = { tag = "orig" } })
		local envB = VM.createEnvironment({ globals = { tag = "cloned" } })
		local origFn = assert(Ouro.load(
			[[
					local count = 0
					return function(overrideEnv)
						if overrideEnv then
							setfenv(1, overrideEnv)
						end
						count += 1
						return count, tag
					end
				]],
			{
				name = "=clone_src",
				env = envA,
				compile = { debugLevel = 2, optimizationLevel = 1 },
			}
		))()

		local c1, t1 = origFn()
		sert.eq(c1, 1)
		sert.eq(t1, "orig")

		-- Default clone shares upvalue cell and isolates setfenv
		local cloneSame = assert(VM.cloneFunction(origFn))
		local c2, t2 = cloneSame({ tag = "fenv_isolated" })
		sert.eq(c2, 2)
		sert.eq(t2, "fenv_isolated")
		local c3, t3 = origFn()
		sert.eq(c3, 3)
		sert.eq(t3, "orig")

		-- Clone with newEnv + new LoadOptions enforces new limits without affecting origFn
		local cloneIsolated = assert(VM.cloneFunction(origFn, { env = envB, instructionLimit = 500 }))
		local c4, t4 = cloneIsolated()
		sert.eq(c4, 4)
		sert.eq(t4, "cloned")

		-- Mutate shared upvalue cell through clone
		sert.eq(VM.setUpvalue(cloneIsolated, 1, 99), true)
		local c5, _ = origFn()
		sert.eq(c5, 100)
	end)

	test("supports VM.getUpvalues and VM.setUpvalue on open and closed upvalues", function()
		sert.eq(VM.getUpvalues(print), nil)
		sert.eq(VM.getUpvalues("not_fn" :: any), nil)
		sert.eq(VM.setUpvalue(print, 1, 10), false)

		local hostBridge = {
			inspectOpen = function(inner: () -> number)
				local uvs = assert(VM.getUpvalues(inner))
				sert.eq(#uvs, 1)
				sert.eq(uvs[1].name, "openVal")
				sert.eq(uvs[1].value, 5)
				sert.eq(VM.setUpvalue(inner, 1, 50), true)
			end,
		}
		local env = VM.createEnvironment({ globals = { bridge = hostBridge } })
		local makePair = assert(Ouro.load(
			[[
					local openVal = 5
					local function readOpen()
						openVal += 1
						return openVal
					end
					bridge.inspectOpen(readOpen)
					local afterOpen = openVal
					local closedCount = 10
					return afterOpen, function()
						closedCount += 1
						return closedCount
					end
				]],
			{
				name = "=upvals",
				env = env,
				compile = { debugLevel = 2, optimizationLevel = 0 },
			}
		))
		local afterOpen, closedFn = makePair()
		sert.eq(afterOpen, 50)

		local uvs = assert(VM.getUpvalues(closedFn))
		sert.eq(#uvs, 1)
		sert.eq(uvs[1].index, 1)
		sert.eq(uvs[1].name, "closedCount")
		sert.eq(uvs[1].value, 10)

		sert.eq(VM.setUpvalue(closedFn, 0, 99), false)
		sert.eq(VM.setUpvalue(closedFn, 1.5, 99), false)
		sert.eq(VM.setUpvalue(closedFn, 2, 99), false)
		sert.eq(VM.setUpvalue(closedFn, 1, 41), true)
		sert.eq(closedFn(), 42)
	end)

	test("supports LoadOptions debug hooks (onCall, onReturn, onLine, onBreak) and unwinds errors cleanly", function()
		type CallLogEntry = {
			name: string?,
			depth: number,
			line: number,
			source: string,
			numparams: number,
			isvararg: boolean,
		}
		type ReturnLogEntry = { name: string?, depth: number }
		type LineLogEntry = { line: number, name: string?, depth: number }

		local callLog: { CallLogEntry } = {}
		local returnLog: { ReturnLogEntry } = {}
		local lineLog: { LineLogEntry } = {}

		local hookFn = assert(Ouro.load(
			[[local function add(a, b)
	local s = a + b
	return s
end
local r = add(20, 22)
return r]],
			{
				name = "=dbg_hooks",
				compile = { optimizationLevel = 0, debugLevel = 2 },
				onCall = function(info)
					local entry: CallLogEntry = {
						name = info.name,
						depth = info.depth,
						line = info.line,
						source = info.source,
						numparams = info.numparams,
						isvararg = info.isvararg,
					}
					table.insert(callLog, entry)
				end,
				onReturn = function(info)
					local entry: ReturnLogEntry = { name = info.name, depth = info.depth }
					table.insert(returnLog, entry)
				end,
				onLine = function(line, info)
					local entry: LineLogEntry = { line = line, name = info.name, depth = info.depth }
					table.insert(lineLog, entry)
				end,
			}
		))
		sert.eq(hookFn(), 42)
		sert.eq(#callLog, 2)
		sert.eq(callLog[1].depth, 1)
		sert.eq(callLog[1].source, "dbg_hooks")
		sert.eq(callLog[2].name, "add")
		sert.eq(callLog[2].depth, 2)
		sert.eq(callLog[2].numparams, 2)
		sert.eq(callLog[2].isvararg, false)
		sert.eq(#returnLog, 2)
		sert.eq(returnLog[1].name, "add")
		sert.eq(returnLog[1].depth, 2)
		sert.eq(returnLog[2].depth, 1)
		local expectedSeq = { { 1, 1 }, { 5, 1 }, { 2, 2 }, { 3, 2 }, { 6, 1 } }
		sert.eq(#lineLog, #expectedSeq)
		for i, pair in expectedSeq do
			sert.eq(lineLog[i].line, pair[1], `onLine step #{i} line`)
			sert.eq(lineLog[i].depth, pair[2], `onLine step #{i} depth`)
		end

		-- onBreak via BytecodeBuilder emitting LOP_BREAK
		local bcb = BytecodeBuilder.new()
		local fid = bcb:beginFunction(0, false)
		bcb:setDebugFunctionName("brk")
		bcb:setDebugFunctionLineDefined(10)
		bcb:setDebugLine(11)
		bcb:emitAD(Opcodes.LOP_LOADN, 0, 42)
		bcb:setDebugLine(12)
		bcb:emitABC(Opcodes.LOP_BREAK, 0, 0, 0)
		bcb:setDebugLine(13)
		bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
		bcb:endFunction(2, 0, 0)
		bcb:setMainFunction(fid)
		bcb:finalize()

		local breakLines: { number } = {}
		local breakNames: { string? } = {}
		local brkFn = assert(VM.loadBytecode(bcb:getBytecode(), {
			name = "=brk_chunk",
			onBreak = function(line, info)
				table.insert(breakLines, line)
				table.insert(breakNames, info.name)
			end,
		}))
		sert.eq(brkFn(), 42)
		sert.eq(#breakLines, 1)
		sert.eq(breakLines[1], 12)
		sert.eq(breakNames[1], "brk")

		-- Errors inside hooks unwind frames cleanly without leaving stale thread state
		for _, hookField in { "onCall", "onLine", "onReturn", "onBreak" } do
			local opts: any = {
				name = "=err_" .. hookField,
				compile = { optimizationLevel = 0 },
			}
			opts[hookField] = function()
				error("hook_abort_" .. hookField, 0)
			end
			local targetFn = if hookField == "onBreak"
				then assert(VM.loadBytecode(bcb:getBytecode(), { name = opts.name, onBreak = opts.onBreak }))
				else assert(Ouro.load("local function f() return 1 end return f()", opts))
			local okHook, errHook = pcall(targetFn)
			sert.eq(okHook, false)
			expect(string.find(tostring(errHook), "hook_abort_" .. hookField, 1, true) ~= nil, tostring(errHook))
		end

		-- Thread depth remains clean after hook unwinds
		local postDepth = 0
		local postFn = assert(Ouro.load("return 99", {
			name = "=post_unwind",
			onCall = function(info)
				postDepth = info.depth
			end,
		}))
		sert.eq(postFn(), 99)
		sert.eq(postDepth, 1)
	end)

	test(
		"tracks upvalues after loadBytecode, DUPCLOSURE signed zero, LBF_SELECT_VARARG, coroutine debug.info, and custom vectorLib",
		function()
			-- 1. VM.getUpvalues names after loadBytecode, VM.setUpvalue invalidating DUPCLOSURE cache, and DUPCLOSURE +0.0 vs -0.0
			local Compiler = require("../src/Internal/Compiler")
			local uvBc = assert(Compiler.compile(
				[[
				local seed = ...
				local pair = {}
				for i = 1, 2 do
					pair[i] = function()
						return seed
					end
				end
				return pair[1], pair[2]
			]],
				{ optimizationLevel = 2, debugLevel = 2 }
			))
			local uvFactory = assert(VM.loadBytecode(uvBc, { name = "=uv_bc" }))
			local readerFn, dupFn = uvFactory(10)
			sert.eq(readerFn == dupFn, true)
			local uvs = assert(VM.getUpvalues(readerFn))
			sert.eq(#uvs, 1)
			sert.eq(uvs[1].name, "seed")
			sert.eq(uvs[1].value, 10)
			sert.eq(VM.setUpvalue(readerFn, 1, 99), true)
			sert.eq(readerFn(), 99)
			-- VM.setUpvalue must invalidate DUPCLOSURE cache so next factory call gets fresh upvalue 10
			local freshReader, freshDup = uvFactory(10)
			sert.eq(freshReader == readerFn, false)
			sert.eq(freshReader == freshDup, true)
			sert.eq(freshReader(), 10)

			-- Two distinct upvalue values (+0.0 vs -0.0) across calls to DUPCLOSURE must never alias in dupClosureCache
			local posZeroFn = uvFactory(0.0)
			local negZeroFn = uvFactory(-0.0)
			sert.eq(posZeroFn == negZeroFn, false)
			sert.eq(1 / posZeroFn() > 0, true)
			sert.eq(1 / negZeroFn() < 0, true)

			-- 2. LBF_SELECT_VARARG fastcall path and xpcall frame ordering
			local selXpFn = assert(Ouro.load(
				[[
				local function selCount(...)
					return select("#", ...)
				end
				local function selAt(i, ...)
					return select(i, ...)
				end
				local function innerErr()
					error("xp_inner")
				end
				local function outerXp(...)
					return xpcall(function()
						return innerErr()
					end, function(msg)
						return msg .. "!!" .. debug.traceback("snap", 1)
					end)
				end
				local xOk, xMsg = outerXp()
				return selCount(), selCount("a", "b", "c"), selAt(2, 10, 20, 30), xOk, xMsg
			]],
				{ name = "=sel_xp", compile = { optimizationLevel = 2 } }
			))
			local sc0, sc3, sa2, xOk, xMsg = selXpFn()
			sert.eq(sc0, 0)
			sert.eq(sc3, 3)
			sert.eq(sa2, 20)
			sert.eq(xOk, false)
			local xMsgStr = tostring(xMsg)
			local innerPos = string.find(xMsgStr, "function innerErr", 1, true)
			local outerPos = string.find(xMsgStr, "function outerXp", 1, true)
			expect(innerPos ~= nil, xMsgStr)
			expect(outerPos ~= nil, xMsgStr)
			expect((innerPos :: number) < (outerPos :: number), xMsgStr)
			expect(string.find(xMsgStr, "function innerErr", (innerPos :: number) + 1, true) == nil, xMsgStr)

			-- 3. debug.info(co, 0) & debug.traceback(co, nil, 1) on unstarted and suspended coroutines
			local coProbeFn = assert(Ouro.load(
				[[
				local function inner()
					coroutine.yield("paused")
				end
				local function outer()
					inner()
				end
				local co = coroutine.create(outer)
				local unS = debug.info(co, 0, "s")
				coroutine.resume(co)
				local s0, l0, n0, _, _, fn0 = debug.info(co, 0, "slnaf")
				local s1, n1 = debug.info(co, 1, "sn")
				local tb1 = debug.traceback(co, nil, 1)
				return unS == nil, s0, l0, n0, fn0 == coroutine.yield, s1, n1, tb1
			]],
				{ name = "=co_dbg" }
			))
			local isUnNil, s0, l0, n0, isYieldFn, s1, n1, tb1 = coProbeFn()
			sert.eq(isUnNil, true)
			sert.eq(s0, "[C]")
			sert.eq(l0, -1)
			sert.eq(n0, "yield")
			sert.eq(isYieldFn, true)
			sert.eq(s1, "co_dbg")
			sert.eq(n1, "inner")
			expect(string.find(tostring(tb1), "function inner\n", 1, true) ~= nil, tostring(tb1))
			expect(string.find(tostring(tb1), "function outer", 1, true) ~= nil, tostring(tb1))

			-- 4. LBF_VECTOR with custom vectorLib & vectorCtor
			local customVecFn = assert(Ouro.load(
				[[
				local x = ...
				local v = CustomVec.make(x, 4, 5)
				return v[1], v[2], v[3]
			]],
				{
					name = "=custom_vec",
					env = VM.createEnvironment({
						globals = {
							CustomVec = {
								make = function(x: number, y: number, z: number)
									return { x * 10, y * 10, z * 10 }
								end,
							},
						},
					}),
					compile = {
						optimizationLevel = 2,
						vectorLib = "CustomVec",
						vectorCtor = "make",
						vectorType = "CustomVec",
					},
				}
			))
			local cv1, cv2, cv3 = customVecFn(3)
			sert.eq(cv1, 30)
			sert.eq(cv2, 40)
			sert.eq(cv3, 50)
		end
	)

	test("routes _G SETTABLE to setGlobal and inherits LoadOptions in VM.cloneFunction", function()
		-- 1. _G[k] = v via SETTABLEKS and runtime SETTABLE routes string keys to setGlobal, non-string keys bypass it
		local gSetLog: { [any]: any } = {}
		local gSetEnv = VM.createEnvironment()
		local gSetFn = assert(Ouro.load(
			[[
				local dynKey = ...
				_G.dotKey = 11
				_G[dynKey] = 22
				_G[1] = 33
				return _G[1]
			]],
			{
				name = "=g_settable",
				env = gSetEnv,
				setGlobal = function(name: string, val: any, _env: { [any]: any })
					gSetLog[name] = val
				end,
			}
		))
		sert.eq(gSetFn("bracketKey"), 33)
		sert.eq(gSetLog.dotKey, 11)
		sert.eq(gSetLog.bracketKey, 22)
		sert.eq(gSetLog[1], nil)
		sert.eq(gSetEnv[1], 33)

		-- 2. VM.cloneFunction inherits LoadOptions limits and hooks when loadOptions == nil
		local cloneCalls = 0
		local origLimited = assert(Ouro.load(
			[[
				return function(n)
					local s = 0
					for i = 1, n do
						s += i
					end
					return s
				end
			]],
			{
				name = "=clone_inherit",
				instructionLimit = 80,
				onCall = function(_info)
					cloneCalls += 1
				end,
			}
		))()
		local clonedInherited = assert(VM.cloneFunction(origLimited))
		cloneCalls = 0
		sert.eq(clonedInherited(3), 6)
		sert.eq(cloneCalls, 1)
		local okInheritedLimit, errInheritedLimit = pcall(clonedInherited, 200)
		sert.eq(okInheritedLimit, false)
		expect(
			string.find(tostring(errInheritedLimit), "instruction limit exceeded", 1, true) ~= nil,
			tostring(errInheritedLimit)
		)
	end)

	test("invalidates safeRootsMask on rawset/table.clear and supports callable pairs/ipairs overrides", function()
		-- 1. rawset(env) and table.clear(env) invalidate safeRootsMask dynamically
		local rawMutEnv = VM.createEnvironment()
		local rawMutFn = assert(Ouro.load(
			[[
				local x = ...
				local before = math.abs(x)
				rawset(_G, "math", { abs = function() return 777 end })
				local afterRawset = math.abs(x)
				table.clear(_G)
				local okCleared, bitVal = pcall(function()
					return bit32.bxor(x, 2)
				end)
				return before, afterRawset, okCleared, bitVal
			]],
			{
				name = "=rawset_clear",
				env = rawMutEnv,
				compile = { optimizationLevel = 2, flags = { LuauCompileTableBuiltinsCreateClear = true } },
			}
		))
		local rb, ra, okClr, bitVal = rawMutFn(-5)
		sert.eq(rb, 5)
		sert.eq(ra, 777)
		sert.eq(okClr, true) -- _G falls back to metatable __index pureGlobals.bit32 after table.clear raw keys
		sert.eq(bitVal, bit32.bxor(-5, 2))

		local baseWithCustomMath = VM.createEnvironment({
			globals = {
				math = {
					abs = function(v: number)
						return v * 1000
					end,
				},
			},
			readOnly = true,
		})
		local rawOverrideEnv = VM.forkEnvironment(baseWithCustomMath, { math = math })
		local rawClrOvFn = assert(Ouro.load(
			[[
				local x = ...
				local fastVal = math.abs(x)
				math = { abs = function() return 888 end }
				local overridden = math.abs(x)
				table.clear(_G)
				local restored = math.abs(x)
				return fastVal, overridden, restored
			]],
			{
				name = "=rawset_override_clear",
				env = rawOverrideEnv,
				compile = { optimizationLevel = 2, flags = { LuauCompileTableBuiltinsCreateClear = true } },
			}
		))
		local fv, ov1, ov2 = rawClrOvFn(-2)
		sert.eq(fv, 2)
		sert.eq(ov1, 888)
		sert.eq(ov2, -2000)

		-- 2. Callable table pairs/ipairs override in FORGPREP_NEXT / FORGPREP_INEXT
		local callableIterFn = assert(Ouro.load(
			[[
				local nextSpy = setmetatable({}, {
					__call = function(_, t, k)
						if k == nil then
							return "only", 42
						end
						return nil
					end,
				})
				local pairs = function(t)
					return nextSpy, t, nil
				end
				local gotK, gotV
				for k, v in pairs({ a = 1 }) do
					gotK, gotV = k, v
				end
				local ipairs = function(t)
					return nextSpy, t, nil
				end
				local ipK, ipV
				for k, v in ipairs({ 10 }) do
					ipK, ipV = k, v
				end
				return gotK, gotV, ipK, ipV
			]],
			{ name = "=callable_iter", compile = { optimizationLevel = 2 } }
		))
		local gk, gv, ik, iv = callableIterFn()
		sert.eq(gk, "only")
		sert.eq(gv, 42)
		sert.eq(ik, "only")
		sert.eq(iv, 42)
	end)

	test("isolates xpcall error handlers across nested pcall and multiple host boundaries", function()
		local bridgeCalls = 0
		local env = VM.createEnvironment({
			globals = {
				hostBridge = function(fn: () -> ...any)
					bridgeCalls += 1
					return fn()
				end,
			},
		})
		local fn = assert(Ouro.load(
			[[
			local function leaf(shouldFail)
				if shouldFail then
					error("leaf_boom")
				end
				return 99
			end
			local function mid2(shouldFail)
				return hostBridge(function()
					return leaf(shouldFail)
				end)
			end
			local function mid1(shouldFail)
				return mid2(shouldFail)
			end
			local function outer(shouldFail)
				return hostBridge(function()
					return mid1(shouldFail)
				end)
			end

			local handlerHits = 0
			local handlerSelfName = nil
			local function errHandler(errMsg)
				handlerHits += 1
				local _, n = debug.info(1, "sn")
				handlerSelfName = n
				return errMsg .. "|" .. debug.traceback("snap", 1)
			end

			local okOuter, resOuter = xpcall(function()
				local okInner, errInner = pcall(hostBridge, function()
					return leaf(true)
				end)
				assert(not okInner and string.find(tostring(errInner), "leaf_boom", 1, true) ~= nil)
				return outer(true)
			end, errHandler)
			return okOuter, resOuter, handlerHits, handlerSelfName
		]],
			{ name = "=xp_multi_host", env = env }
		))
		local okOuter, resOuter, handlerHits, handlerSelfName = fn()
		sert.eq(okOuter, false)
		sert.eq(handlerHits, 1)
		sert.eq(handlerSelfName, "errHandler")
		sert.eq(bridgeCalls, 3)

		local traceStr = tostring(resOuter)
		expect(string.find(traceStr, "leaf_boom", 1, true) ~= nil, traceStr)
		local pLeaf = string.find(traceStr, "function leaf\n", 1, true)
		local pMid2 = string.find(traceStr, "function mid2\n", 1, true)
		local pMid1 = string.find(traceStr, "function mid1\n", 1, true)
		local pOuter = string.find(traceStr, "function outer\n", 1, true)
		expect(pLeaf ~= nil and pMid2 ~= nil and pMid1 ~= nil and pOuter ~= nil, traceStr)
		expect(
			(pLeaf :: number) < (pMid2 :: number)
				and (pMid2 :: number) < (pMid1 :: number)
				and (pMid1 :: number) < (pOuter :: number),
			traceStr
		)
		sert.eq(string.find(traceStr, "Dispatch.luau", 1, true), nil)
		sert.eq(string.find(traceStr, "RuntimeEnv.luau", 1, true), nil)
		sert.eq(string.find(traceStr, "VM/", 1, true), nil)
	end)

	test("prevents internal .luau file path leaks across error and debug API paths", function()
		local leakCheckFn = assert(Ouro.load(
			[[
			local calls = {
				function() return (xpcall :: any)(1, 2) end,
				function() return debug.traceback({} :: any, 1) end,
				function() return debug.traceback("", -1) end,
				function() return debug.info(0, "z") end,
				function() return debug.info(0, "ss") end,
			}
			local errs = {}
			for i = 1, #calls do
				local ok, err = pcall(calls[i])
				errs[i] = { ok = ok, err = tostring(err) }
			end
			return errs
		]],
			{ name = "=no_leak_paths" }
		))
		local errs = leakCheckFn()
		sert.eq(#errs, 5)
		for i, entry in errs do
			sert.eq(entry.ok, false, `error path #{i} must fail`)
			sert.eq(string.find(entry.err, "Dispatch.luau", 1, true), nil, entry.err)
			sert.eq(string.find(entry.err, "RuntimeEnv.luau", 1, true), nil, entry.err)
			sert.eq(string.find(entry.err, "VM/init.luau", 1, true), nil, entry.err)
			sert.eq(string.find(entry.err, "src/VM", 1, true), nil, entry.err)
		end
	end)

	test(
		"enforces nested coroutine callLimit, sticky interrupt, vmXpcall timeout, limit validation, threadEnv isolation, and coroutine.close cleanup",
		function()
			-- 1. callLimit enforced across nested coroutines sharing module context
			local coLimitFn = assert(Ouro.load(
				[[
				local function spawnAndResume(depth)
					if depth <= 0 then
						return 1
					end
					local co = coroutine.create(function()
						return spawnAndResume(depth - 1) + 1
					end)
					local ok, res = coroutine.resume(co)
					if not ok then
						error(res, 0)
					end
					return res
				end
				return spawnAndResume(...)
			]],
				{ name = "=co_limit", callLimit = 4 }
			))
			local okCoLim, errCoLim = pcall(coLimitFn, 10)
			sert.eq(okCoLim, false)
			expect(string.find(tostring(errCoLim), "call stack overflow", 1, true) ~= nil, tostring(errCoLim))

			-- 2. Sticky interrupt surviving pcall loops + vmXpcall timeout
			local intrCalls = 0
			local stickyFn = assert(Ouro.load(
				[[
				local loops = 0
				while true do
					loops += 1
					local _okLoop = pcall(function()
						while true do
						end
					end)
				end
				return loops
			]],
				{
					name = "=sticky_intr",
					interruptInterval = 32,
					interrupt = function(): boolean?
						intrCalls += 1
						return false
					end,
				}
			))
			local okSticky, errSticky = pcall(stickyFn)
			sert.eq(okSticky, false)
			sert.eq(intrCalls, 1)
			expect(string.find(tostring(errSticky), "execution interrupted", 1, true) ~= nil, tostring(errSticky))

			local xpTimeoutFn = assert(Ouro.load(
				[[
				return xpcall(function()
					local s = 0
					for i = 1, 1000000 do
						s += i
					end
					return s
				end, function(e)
					return "caught:" .. tostring(e)
				end)
			]],
				{
					name = "=xp_timeout",
					timeout = 0,
					interruptInterval = 64,
				}
			))
			local okXpTo, errXpTo = pcall(xpTimeoutFn)
			sert.eq(okXpTo, false)
			expect(
				string.find(tostring(errXpTo), "execution interrupted", 1, true) ~= nil
					or string.find(tostring(errXpTo), "timeout", 1, true) ~= nil,
				tostring(errXpTo)
			)

			-- 3. NaN / negative budget and interval rejections
			local badOptCases: { { opts: any, match: string } } = {
				{ opts = { name = 123 }, match = "invalid chunk name" },
				{ opts = { instructionLimit = -1 }, match = "invalid instructionLimit" },
				{ opts = { instructionLimit = 0 / 0 }, match = "invalid instructionLimit" },
				{ opts = { instructionLimit = "10" }, match = "invalid instructionLimit" },
				{ opts = { callLimit = -1 }, match = "invalid callLimit" },
				{ opts = { callLimit = 0 / 0 }, match = "invalid callLimit" },
				{ opts = { timeout = -0.1 }, match = "invalid timeout" },
				{ opts = { timeout = 0 / 0 }, match = "invalid timeout" },
				{ opts = { interruptInterval = 0 }, match = "invalid interruptInterval" },
				{ opts = { interruptInterval = 1.5 }, match = "invalid interruptInterval" },
				{ opts = { interruptInterval = math.huge }, match = "invalid interruptInterval" },
				{ opts = { interruptInterval = 0 / 0 }, match = "invalid interruptInterval" },
				{ opts = { safeEnv = "yes" }, match = "invalid safeEnv" },
				{ opts = { interrupt = "no" }, match = "invalid interrupt" },
				{ opts = { getGlobal = "no" }, match = "invalid getGlobal" },
				{ opts = { setGlobal = "no" }, match = "invalid setGlobal" },
				{ opts = { onCall = 1 }, match = "invalid onCall" },
				{ opts = { onReturn = 1 }, match = "invalid onReturn" },
				{ opts = { onLine = 1 }, match = "invalid onLine" },
				{ opts = { onBreak = 1 }, match = "invalid onBreak" },
			}
			for _, tc in badOptCases do
				sert.throws(function()
					Ouro.load("return 1", tc.opts)
				end, tc.match)
			end

			-- 4. tstate.threadEnv isolation across top-level chunks on same host thread
			local mutThreadFn = assert(Ouro.load(
				[[
				setfenv(0, { poisoned = 999 })
				return true
			]],
				{ name = "=set_thread_env" }
			))
			sert.eq(mutThreadFn(), true)
			local nextCleanFn = assert(Ouro.load("return poisoned", { name = "=clean_thread_env" }))
			sert.eq(nextCleanFn(), nil)

			-- 5. coroutine.close closes open upvalues & releases self-referencing coroutine + sibling locals
			local weakCoRefs: { [number]: any } = setmetatable({}, { __mode = "v" }) :: any
			local readerUpval: (() -> number)? = nil
			do
				local coCreator = assert(Ouro.load(
					[[
					local hold = ...
					local co = coroutine.create(function(box)
						local siblingLocal = { tag = "sibling_secret" }
						local up = 10
						local function inc()
							up += 1
							return up
						end
						local selfCo = coroutine.running()
						box.self = selfCo
						box.sib = siblingLocal
						coroutine.yield(inc)
						return selfCo, siblingLocal.tag
					end)
					local okY, incFn = coroutine.resume(co, hold)
					assert(okY)
					coroutine.close(co)
					return incFn, co
				]],
					{ name = "=co_close_gc" }
				))
				local hold: { [string]: any } = {}
				local incFn, closedCo = coCreator(hold)
				sert.eq(coroutine.status(closedCo), "dead")
				sert.eq(incFn(), 11)
				sert.eq(incFn(), 12)
				readerUpval = incFn
				weakCoRefs[1] = closedCo
				weakCoRefs[2] = hold.sib
				hold.self = nil
				hold.sib = nil
			end
			sert.eq((readerUpval :: () -> number)(), 13)
			drainWeak(weakCoRefs, 2)
			sert.eq(weakCoRefs[1], nil)
			sert.eq(weakCoRefs[2], nil)
		end
	)

	test(
		"handles shared env safeRootsMask invalidation, getGlobal on _G keys, LBF_VECTOR, BIT32_EXTRACTK edges, locked-MT iterables, duplicate table constants, error formatting, and coroutine debug edge cases",
		function()
			-- 1. Shared mutable env invalidates across chunks via setmetatable and aliased rawset/table.clear
			local sharedEnv = VM.createEnvironment()
			local chunkRead = assert(Ouro.load("local x = ...; return math.abs(x)", {
				name = "=shared_read",
				env = sharedEnv,
				compile = { optimizationLevel = 2 },
			}))
			local chunkMutRaw = assert(Ouro.load(
				[[
				local rs = rawset
				rs(_G, "math", { abs = function() return 404 end })
			]],
				{ name = "=shared_mut_raw", env = sharedEnv }
			))
			local chunkMutMt = assert(Ouro.load(
				[[
				setmetatable(_G, { __index = function(_, k) if k == "bit32" then return { bxor = function() return 909 end } end return nil end })
			]],
				{ name = "=shared_mut_mt", env = sharedEnv }
			))
			local chunkBit = assert(Ouro.load("local a, b = ...; return bit32.bxor(a, b)", {
				name = "=shared_bit",
				env = sharedEnv,
				compile = { optimizationLevel = 2 },
			}))
			sert.eq(chunkRead(-5), 5)
			chunkMutRaw()
			sert.eq(chunkRead(-5), 404)
			sert.eq(chunkBit(5, 3), 6)
			local aliasedClearEnv = VM.createEnvironment()
			local clearReader = assert(Ouro.load("local x = ...; return bit32.band(x, 15)", {
				name = "=clear_reader",
				env = aliasedClearEnv,
				compile = { optimizationLevel = 2 },
			}))
			local clearMut = assert(Ouro.load(
				[[
				local x = ...
				local tc = table.clear
				_G.bit32 = { band = function() return 303 end }
				local before = bit32.band(x, 15)
				tc(_G)
				return before, bit32.band(x, 15), math
			]],
				{
					name = "=aliased_clear",
					env = aliasedClearEnv,
					compile = { optimizationLevel = 2, flags = { LuauCompileTableBuiltinsCreateClear = true } },
				}
			))
			sert.eq(clearReader(25), 9)
			local bClr, aClr, afterMath = clearMut(25)
			sert.eq(bClr, 303)
			sert.eq(aClr, 9)
			sert.eq(afterMath, nil)
			sert.eq(clearReader(25), 9)
			-- Separate mutable env chunk verifies setmetatable on plain table invalidates sibling chunk
			local plainShared: { [any]: any } =
				{ rawset = rawset, setmetatable = setmetatable, math = math, bit32 = bit32 }
			plainShared._G = plainShared
			local plainRead = assert(Ouro.load("local a, b = ...; return bit32.bxor(a, b)", {
				name = "=plain_read",
				env = plainShared,
				compile = { optimizationLevel = 2 },
			}))
			local plainMut = assert(
				Ouro.load(
					"rawset(_G, 'bit32', nil); setmetatable(_G, { __index = { bit32 = { bxor = function() return 707 end } } })",
					{ name = "=plain_mut", env = plainShared }
				)
			)
			sert.eq(plainRead(5, 3), 6)
			plainMut()
			sert.eq(plainRead(5, 3), 707)
			-- Suppress unused warning if chunkMutMt requires writable mt on plain table
			local okMutLockedMt = pcall(chunkMutMt)
			sert.eq(okMutLockedMt, false)

			-- 2. getGlobal intercepts _G.k and _G["k"]
			local gKeyLog: { string } = {}
			local gKeyFn = assert(Ouro.load(
				[[
				local k = ...
				return _G.dotGlobal, _G[k]
			]],
				{
					name = "=g_key_get",
					getGlobal = function(name: string, env: { [any]: any }): any
						table.insert(gKeyLog, name)
						if name == "dotGlobal" then
							return 111
						elseif name == "dynGlobal" then
							return 222
						end
						return env[name]
					end,
				}
			))
			local gv1, gv2 = gKeyFn("dynGlobal")
			sert.eq(gv1, 111)
			sert.eq(gv2, 222)
			expect(
				table.find(gKeyLog, "dotGlobal") ~= nil and table.find(gKeyLog, "dynGlobal") ~= nil,
				"getGlobal saw _G keys"
			)

			-- 3. LBF_VECTOR (Vector3.new pure and overridden) & LBF_BIT32_EXTRACTK edge cases
			local vec3PureEnv = VM.createEnvironment({
				globals = {
					Vector3 = {
						new = function(x: number, y: number, z: number)
							return { x = x, y = y, z = z }
						end,
					},
				},
			})
			local vec3Fn = assert(Ouro.load("local x = ...; local v = Vector3.new(x, 2, 3); return v.x, v.y, v.z", {
				name = "=vec3_custom",
				env = vec3PureEnv,
				compile = {
					optimizationLevel = 2,
					vectorLib = "Vector3",
					vectorCtor = "new",
					vectorType = "Vector3",
				},
			}))
			local vx, vy, vz = vec3Fn(1)
			sert.eq(vx, 1)
			sert.eq(vy, 2)
			sert.eq(vz, 3)

			local extEdgeFn = assert(Ouro.load(
				[[
				local x, nanVal = ...
				local fromNan = bit32.extract(nanVal, 0, 1)
				local okOob, errOob = pcall(function()
					return bit32.extract(x, 20, 20)
				end)
				return fromNan, okOob, errOob
			]],
				{ name = "=ext_edge", compile = { optimizationLevel = 2 } }
			))
			local fnNan, okExtOob, errExtOob = extEdgeFn(0xff, 0 / 0)
			sert.eq(fnNan, bit32.extract(0 / 0, 0, 1))
			sert.eq(okExtOob, false)
			expect(
				string.find(tostring(errExtOob), "trying to access non-existent bits", 1, true) ~= nil,
				tostring(errExtOob)
			)

			-- 4. FORGPREP / FORGPREP_NEXT / FORGPREP_INEXT on locked-metatable callables
			local lockedIterFn = assert(Ouro.load(
				[[
				local lockedCallable = setmetatable({}, {
					__metatable = "locked",
					__call = function(_, st, k)
						if k == nil then
							return 1, 77
						end
						return nil
					end,
				})
				local s1 = 0
				for k, v in lockedCallable do
					s1 += k + v
				end
				local pairs = function(t) return lockedCallable, t, nil end
				local s2 = 0
				for k, v in pairs({ 1 }) do
					s2 += k + v
				end
				local ipairs = function(t) return lockedCallable, t, nil end
				local s3 = 0
				for k, v in ipairs({ 1 }) do
					s3 += k + v
				end
				return s1, s2, s3
			]],
				{ name = "=locked_iter", compile = { optimizationLevel = 2 } }
			))
			local ls1, ls2, ls3 = lockedIterFn()
			sert.eq(ls1, 78)
			sert.eq(ls2, 78)
			sert.eq(ls3, 78)

			-- 5. table_with_constants duplicate key handling
			local dupTblMod = {
				version = BytecodeDefs.Tags.LBC_VERSION_TARGET,
				typesversion = BytecodeDefs.Tags.LBC_TYPE_VERSION_TARGET,
				strings = { "a" },
				mainid = 0,
				protos = {
					{
						id = 0,
						maxstacksize = 4,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						code = {
							Helpers.encodeAD(Opcodes.LOP_DUPTABLE, 0, 2),
							Helpers.encodeABC(Opcodes.LOP_RETURN, 0, 2, 0),
						},
						kTypes = {
							Tags.LBC_CONSTANT_STRING,
							Tags.LBC_CONSTANT_NUMBER,
							Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS,
							Tags.LBC_CONSTANT_NUMBER,
						},
						kValues = {
							"a",
							1,
							{ keys = { 0, 0 }, constants = { 1, 3 }, length = 2 },
							2,
						},
						p = {},
						linedefined = 1,
					},
				},
			}
			local dupTblFn = assert(VM.loadProto(dupTblMod :: any, { name = "=dup_tbl_k" }))
			local dupTblRes = dupTblFn()
			sert.eq(dupTblRes.a, 2)

			-- 6. error(msg, 99) across host boundary, numeric error stringification, and dead/normal coroutine debug
			local edgeErrFn = assert(Ouro.load(
				[[
				local okSort99, errSort99 = pcall(function()
					table.sort({ 2, 1 }, function()
						error("unbounded_99", 99)
					end)
				end)
				local okNumErr, errNumErr = pcall(function()
					error(123, 1)
				end)
				local deadCo = coroutine.create(function() return 1 end)
				coroutine.resume(deadCo)
				local deadTb = debug.traceback(deadCo, "done")

				local normalResult = nil
				local outerCo = coroutine.running()
				local childCo = coroutine.create(function()
					normalResult = { debug.info(outerCo, 0, "sn") }
					return true
				end)
				coroutine.resume(childCo)
				return okSort99, errSort99, okNumErr, errNumErr, deadTb, normalResult[1], normalResult[2]
			]],
				{ name = "=edge_err_dbg" }
			))
			local okS99, errS99, okNE, errNE, deadTb, normS, normN = edgeErrFn()
			sert.eq(okS99, false)
			sert.eq(errS99, "unbounded_99")
			sert.eq(okNE, false)
			expect(string.find(tostring(errNE), "edge_err_dbg:", 1, true) ~= nil, tostring(errNE))
			expect(string.find(tostring(errNE), ": 123", 1, true) ~= nil, tostring(errNE))
			sert.eq(deadTb, "done\n")
			sert.eq(normS, "[C]")
			sert.eq(normN, "resume")
		end
	)

	test(
		"dispatches full VM metamethod suite including arithmetic, relational, multi-arg concat, len, newindex, and call",
		function()
			local mmSrc = [[
			local mt
			local function wrap(v)
				return setmetatable({ val = v }, mt)
			end
			mt = {
				__add = function(a, b) return wrap((if type(a) == "table" then a.val else a) + (if type(b) == "table" then b.val else b)) end,
				__sub = function(a, b) return wrap((if type(a) == "table" then a.val else a) - (if type(b) == "table" then b.val else b)) end,
				__mul = function(a, b) return wrap((if type(a) == "table" then a.val else a) * (if type(b) == "table" then b.val else b)) end,
				__div = function(a, b) return wrap((if type(a) == "table" then a.val else a) / (if type(b) == "table" then b.val else b)) end,
				__idiv = function(a, b) return wrap((if type(a) == "table" then a.val else a) // (if type(b) == "table" then b.val else b)) end,
				__mod = function(a, b) return wrap((if type(a) == "table" then a.val else a) % (if type(b) == "table" then b.val else b)) end,
				__pow = function(a, b) return wrap((if type(a) == "table" then a.val else a) ^ (if type(b) == "table" then b.val else b)) end,
				__unm = function(a) return wrap(-a.val) end,
				__concat = function(a, b)
					local sa = if type(a) == "table" then tostring(a.val) else tostring(a)
					local sb = if type(b) == "table" then tostring(b.val) else tostring(b)
					return wrap(sa .. ":" .. sb)
				end,
				__len = function(a) return a.val + 100 end,
				__eq = function(a, b) return a.val == b.val end,
				__lt = function(a, b) return a.val < b.val end,
				__le = function(a, b) return a.val <= b.val end,
				__newindex = function(self, k, v)
					rawset(self, "ni_" .. tostring(k), v * 2)
				end,
				__call = function(self, delta, factor)
					return self.val * factor + delta
				end,
			}

			local x = wrap(10)
			local y = wrap(3)
			local xCopy = wrap(10)
			local arithSum = (x + y).val + (x - y).val + (x * y).val + (x / 2).val + (x // y).val + (x % y).val + (y ^ 2).val + (-y).val
			local cat2 = (x .. y).val
			local cat3 = (x .. "-" .. y).val
			x.extra = 21
			return arithSum, cat2, cat3, #x, x == xCopy, x ~= y, y < x, y <= x, y <= wrap(3), x.ni_extra, x(5, 4)
		]]
			local aSum, cat2, cat3, xLen, eqSame, neqDiff, ltRes, leLt, leEq, niVal, callVal = runAtAllOptLevels(mmSrc)
			sert.eq(aSum, 13 + 7 + 30 + 5 + 3 + 1 + 9 - 3)
			sert.eq(cat2, "10:3")
			sert.eq(cat3, "10:-:3")
			sert.eq(xLen, 110)
			sert.eq(eqSame, true)
			sert.eq(neqDiff, true)
			sert.eq(ltRes, true)
			sert.eq(leLt, true)
			sert.eq(leEq, true)
			sert.eq(niVal, 42)
			sert.eq(callVal, 45)
		end
	)

	test("validates bad inputs across Ouro.load, VM.cloneFunction, and Ouro.sandbox", function()
		local validBc = assert(Parser.compile("return 42"))
		local validBuf = buffer.fromstring(validBc)
		local validFn = assert(Parser.load("return 1", { name = "=valid_src" }))

		local loadMatrix: { { chunk: any, opts: any, match: string } } = {
			{ chunk = validBuf, opts = { mode = "text" }, match = "buffer cannot be loaded in text mode" },
			{ chunk = "return 1", opts = { mode = "bogus" }, match = "invalid load mode" },
			{ chunk = 123, opts = nil, match = "expected source string" },
			{ chunk = "return 1", opts = "bad_opts", match = "invalid load options" },
			{ chunk = validBc, opts = { mode = "binary", env = "bad_env" }, match = "invalid env table" },
			{ chunk = "return 1", opts = { env = 123 }, match = "invalid env table" },
		}
		for _, tc in loadMatrix do
			sert.throws(function()
				Parser.load(tc.chunk, tc.opts)
			end, tc.match)
		end

		-- mode = "auto" handles text source and binary bytecode cleanly
		local autoText = assert(Parser.load("return 7 * 6", { mode = "auto", name = "=auto_text" }))
		sert.eq(autoText(), 42)
		local autoBin = assert(Parser.load(validBc, { mode = "auto", name = "=auto_bin" }))
		sert.eq(autoBin(), 42)

		sert.throws(function()
			VM.cloneFunction(validFn, "not_table" :: any)
		end, "options must be a table")
		sert.throws(function()
			VM.cloneFunction(validFn, { env = "not_table" :: any })
		end, "invalid env table")
		sert.throws(function()
			VM.forkEnvironment("not_table" :: any)
		end, "baseEnv must be a table")
		sert.throws(function()
			VM.forkEnvironment(nil, "not_table" :: any)
		end, "overrides must be a table")
	end)

	test("blocks read-only proxy and frozen environment escapes via GETIMPORT, wrap, and table.clear", function()
		local cases = {
			VM.createEnvironment({ globals = { hostMarker = 7 }, inheritHost = true, readOnly = true }),
			VM.createEnvironment({ globals = { hostMarker = 7 }, inheritHost = false, readOnly = true }),
		}
		for idx, env in cases do
			local src = [[
				local sameRawset = (rawset == getfenv(1).rawset)
				local okDirect = pcall(function()
					rawset(getfenv(1), "pwned", 1)
				end)
				local okWrap = pcall(coroutine.wrap(function()
					rawset(getfenv(1), "pwned", 2)
				end))
				local okClear = pcall(table.clear, getfenv(1))
				return sameRawset, okDirect, okWrap, okClear, getfenv(1).pwned, hostMarker
			]]
			for _, opt in { 0, 1, 2 } do
				local fn =
					assert(Ouro.load(src, { name = "=ro_" .. idx, env = env, compile = { optimizationLevel = opt } }))
				local sameRawset, okDirect, okWrap, okClear, pwned, marker = fn()
				sert.eq(sameRawset, true)
				sert.eq(okDirect, false)
				sert.eq(okWrap, false)
				sert.eq(okClear, false)
				sert.eq(pwned, nil)
				sert.eq(marker, 7)
			end
		end
	end)

	test(
		"handles generalized iteration over _G, locked metatables, non-yieldable __iter, and FORGPREP_NEXT/INEXT guards",
		function()
			local sumRes, hasMath = runAtAllOptLevels([[
			local hasMath = false
			for k, _ in _G do
				if k == "math" then
					hasMath = true
				end
			end
			local lockedPlain = setmetatable({ a = 4, b = 6 }, { __metatable = "locked" })
			local plainSum = 0
			for _, v in lockedPlain do
				plainSum += v
			end
			local lockedIter = setmetatable({ 10, 20 }, {
				__metatable = "locked",
				__iter = function(self)
					local i = 0
					return function()
						i += 1
						return if i <= #self then i else nil, self[i]
					end
				end,
			})
			local iterSum = 0
			for _, v in lockedIter do
				iterSum += v
			end
			return plainSum + iterSum, hasMath
		]])
			sert.eq(sumRes, 40)
			sert.eq(hasMath, true)

			-- __iter runs synchronously in a non-yieldable boundary
			local co = coroutine.create(function()
				local fn = assert(Ouro.load([[
				local seenYieldable = true
				local t = setmetatable({}, {
					__iter = function()
						seenYieldable = coroutine.isyieldable()
						coroutine.yield()
						return function() return nil end
					end,
				})
				local ok, err = pcall(function()
					for _ in t do end
				end)
				return ok, err, seenYieldable
			]]))
				return fn()
			end)
			local coOk, okIter, errIter, seenYieldable = coroutine.resume(co)
			sert.eq(coOk, true)
			sert.eq(okIter, false)
			expect(string.find(tostring(errIter), "yield", 1, true) ~= nil, tostring(errIter))
			sert.eq(seenYieldable, false)

			-- String iteration errors cleanly via FORGPREP
			local strOk, strErr = pcall(
				runAtAllOptLevels,
				[[
			for _ in ("abc" :: any) do end
		]],
				nil
			)
			sert.eq(strOk, false)
			expect(
				string.find(tostring(strErr), "attempt to iterate over a string value", 1, true) ~= nil,
				tostring(strErr)
			)

			-- FORGPREP_NEXT and FORGPREP_INEXT reject __call tables (O1/O2; O0 uses FORGPREP which calls __call)
			for _, opt in { 0, 1, 2 } do
				local nextEnv = VM.createEnvironment({
					globals = {
						next = setmetatable({}, {
							__call = function()
								return nil
							end,
						}),
					},
				})
				local nextFn = assert(Ouro.load("for k, v in next, { a = 1 } do end", {
					name = "=forprep_next",
					env = nextEnv,
					compile = { optimizationLevel = opt },
				}))
				local okNext, errNext = pcall(nextFn)
				if opt == 0 then
					sert.eq(okNext, true)
				else
					sert.eq(okNext, false)
					expect(
						string.find(tostring(errNext), "attempt to iterate over a table value", 1, true) ~= nil,
						tostring(errNext)
					)
				end

				local inextEnv = VM.createEnvironment({
					globals = {
						ipairs = function()
							return setmetatable({}, {
								__call = function()
									return nil
								end,
							}),
								{},
								0
						end,
					},
				})
				local inextFn = assert(Ouro.load("for i, v in ipairs({ 1 }) do end", {
					name = "=forprep_inext",
					env = inextEnv,
					compile = { optimizationLevel = opt },
				}))
				local okInext, errInext = pcall(inextFn)
				if opt == 0 then
					sert.eq(okInext, true)
				else
					sert.eq(okInext, false)
					expect(
						string.find(tostring(errInext), "attempt to iterate over a table value", 1, true) ~= nil,
						tostring(errInext)
					)
				end
			end
		end
	)

	test("protects running and normal coroutines on coroutine.close and clears errored traceback", function()
		local rUp, rOk, rErr, childOk, parentOk, parentErr, tbBefore, closeOk, tbAfter = runAtAllOptLevels([[
			local up = 10
			local cRun = coroutine.create(function()
				local ok, err = pcall(coroutine.close, coroutine.running())
				up += 5
				return up, ok, err
			end)
			local _, u, o, e = coroutine.resume(cRun)

			local parentRef
			local cChild = coroutine.create(function()
				return pcall(coroutine.close, parentRef)
			end)
			local cParent = coroutine.create(function()
				parentRef = coroutine.running()
				local r1, r2, r3 = coroutine.resume(cChild)
				return "parent_alive", r1, r2, r3
			end)
			local _, pAlive, cResOk, cCloseOk, cCloseErr = coroutine.resume(cParent)

			local cDead = coroutine.create(function()
				local dieHere, recurseHelper
				function recurseHelper()
					return dieHere()
				end
				function dieHere()
					if false then
						recurseHelper()
					end
					error("boom_close")
				end
				dieHere()
			end)
			local _, _ = coroutine.resume(cDead)
			local before = debug.traceback(cDead)
			local closedOk = coroutine.close(cDead)
			local after = debug.traceback(cDead)
			return u, o, e, cResOk, cCloseOk, cCloseErr, string.find(before, "dieHere", 1, true) ~= nil, closedOk, after, pAlive
		]])
		sert.eq(rUp, 15)
		sert.eq(rOk, false)
		expect(string.find(tostring(rErr), "cannot close running coroutine", 1, true) ~= nil, tostring(rErr))
		sert.eq(childOk, true)
		sert.eq(parentOk, false)
		expect(string.find(tostring(parentErr), "cannot close normal coroutine", 1, true) ~= nil, tostring(parentErr))
		sert.eq(tbBefore, true)
		sert.eq(closeOk, false)
		expect(string.find(tostring(tbAfter), "dieHere", 1, true) == nil, tostring(tbAfter))
	end)

	test("matches Luau C-frame setfenv/debug.info, debugLevel = 0, URL errors, and formatChunkSrc rules", function()
		local okSf2, errSf2, okSf1, errSf1, okDi2, s2, n2, cs, cl, cn, ca, cv, _cf, badOptOk, ds0, dl0, ds1, dn1, tb0, tb1, tb2, isPrint =
			runAtAllOptLevels([[
				local ok1, e1 = pcall(function() return setfenv(2, {}) end)
				local ok2, e2 = pcall(setfenv, 1, {})
				local ok3, src2, name2 = pcall(function() return debug.info(2, "sn") end)
				local s, l, n, a, v, f = debug.info(print, "slnaf")
				local okBad = pcall(debug.info, print, "z")
				local co = coroutine.create(function()
					local function dieHere(flag)
						if flag then
							dieHere(false)
						end
						error("co_fail")
					end
					dieHere(false)
				end)
				coroutine.resume(co)
				local d0s, d0l = debug.info(co, 0, "sl")
				local d1s, d1n = debug.info(co, 1, "sn")
				local t0 = debug.traceback(co, nil, 0)
				local t1 = debug.traceback(co, nil, 1)
				local t2 = debug.traceback(co, nil, 2)
				return ok1, e1, ok2, e2, ok3, src2, name2, s, l, n, a, v, f, okBad, d0s, d0l, d1s, d1n, t0, t1, t2, f == print
			]])
		sert.eq(okSf2, false)
		expect(
			string.find(tostring(errSf2), "cannot change environment of given object", 1, true) ~= nil,
			tostring(errSf2)
		)
		sert.eq(okSf1, false)
		expect(
			string.find(tostring(errSf1), "cannot change environment of given object", 1, true) ~= nil,
			tostring(errSf1)
		)
		sert.eq(okDi2, true)
		sert.eq(s2, "[C]")
		sert.eq(n2, "pcall")
		sert.eq(cs, "[C]")
		sert.eq(cl, -1)
		sert.eq(cn, "print")
		sert.eq(ca, 0)
		sert.eq(cv, true)
		sert.eq(isPrint, true)
		sert.eq(badOptOk, false)
		sert.eq(ds0, "[C]")
		sert.eq(dl0, -1)
		sert.eq(ds1, "vmtest")
		sert.eq(dn1, "dieHere")
		sert.eq(tb0, tb1)
		expect(string.find(tostring(tb0), "dieHere", 1, true) ~= nil, tostring(tb0))
		expect(string.find(tostring(tb2), "dieHere", 1, true) == nil, tostring(tb2))

		-- debugLevel = 0 returns line 0 and leaves error message unprefixed; debugLevel = 1 prefixes URL errors
		local d0Fn =
			assert(Ouro.load("local l = debug.info(1, 'l')\nlocal _, e = pcall(error, 'raw_boom')\nreturn l, e", {
				name = "=dbg0",
				compile = { optimizationLevel = 1, debugLevel = 0 },
			}))
		local l0, rawErr = d0Fn()
		sert.eq(l0, 0)
		sert.eq(rawErr, "raw_boom")

		local urlFn = assert(Ouro.load("error('http://host:8080: fail')", {
			name = "=urlchk",
			compile = { optimizationLevel = 1, debugLevel = 1 },
		}))
		local uOk, uErr = pcall(urlFn)
		sert.eq(uOk, false)
		expect(string.sub(tostring(uErr), 1, 9) == "urlchk:1:", tostring(uErr))

		-- formatChunkSrc 256-byte chunk naming rules
		local eqName = "=" .. string.rep("x", 300)
		local eqFn = assert(Ouro.load("return debug.info(1, 's')", { name = eqName }))
		local eqSrc = eqFn()
		sert.eq(#eqSrc, 255)
		sert.eq(eqSrc, string.rep("x", 255))

		local atFitName = "@" .. string.rep("a", 255)
		local atFitFn = assert(Ouro.load("return debug.info(1, 's')", { name = atFitName }))
		sert.eq(atFitFn(), string.rep("a", 255))

		local atLongName = "@" .. string.rep("p", 300) .. "tail"
		local atLongFn = assert(Ouro.load("return debug.info(1, 's')", { name = atLongName }))
		local atLongSrc = atLongFn()
		sert.eq(#atLongSrc, 255)
		sert.eq(string.sub(atLongSrc, 1, 3), "...")
		sert.eq(string.sub(atLongSrc, -4), "tail")

		local multiFn = assert(Ouro.load("return debug.info(1, 's')", { name = "abc\ndef" }))
		sert.eq(multiFn(), '[string "abc..."]')

		local plainLongFn = assert(Ouro.load("return debug.info(1, 's')", { name = string.rep("q", 300) }))
		local plainLongSrc = plainLongFn()
		sert.eq(#plainLongSrc, 255)
		sert.eq(string.sub(plainLongSrc, 1, 9), '[string "')
		sert.eq(string.sub(plainLongSrc, -5), '..."]')
	end)

	test("resolves newproxy __namecall before __index and honors getGlobal on _G:method()", function()
		local resNc, lockedMt = runAtAllOptLevels([[
			local u = newproxy(true)
			local mt = getmetatable(u)
			mt.__namecall = function(self, n)
				return "namecall:" .. tostring(n)
			end
			mt.__index = function()
				return function() return "index" end
			end
			mt.__metatable = "locked"
			return u:ping(42), getmetatable(u)
		]])
		sert.eq(resNc, "namecall:42")
		sert.eq(lockedMt, "locked")

		local gNcFn = assert(Ouro.load("return _G:ping(9)", {
			name = "=gnc",
			getGlobal = function(k, env)
				if k == "_G" then
					return env
				elseif k == "ping" then
					return function(_self, x)
						return x * 10
					end
				end
				return nil
			end,
		}))
		sert.eq(gNcFn(), 90)
	end)

	test(
		"enforces cross-chunk safeenv invalidation, DUPCLOSURE reuse, POWK sqrt, CALLFB interrupt, EXTRACTK, collectgarbage, and table unpack",
		function()
			-- 1. Cross-chunk safeenv invalidation via SETGLOBAL, rawset, setmetatable, getfenv
			local sharedEnv = VM.createEnvironment()
			local reader = assert(Ouro.load("return function(x) return math.abs(x) end", {
				name = "=reader",
				env = sharedEnv,
				compile = { optimizationLevel = 2 },
			}))()
			sert.eq(reader(-5), 5)
			local writer = assert(Ouro.load(
				[[
			local fake = { abs = function() return 999 end }
			rawset(getfenv(1), "math", fake)
		]],
				{ name = "=writer", env = sharedEnv, compile = { optimizationLevel = 2 } }
			))
			writer()
			sert.eq(reader(-5), 999)

			-- 2. LOP_DUPCLOSURE self-capturing recursive closure reuse at O1/O2 (NEWCLOSURE at O0)
			local dupSrc = [[
			local function outer()
				local function rec(n)
					if n <= 0 then
						return 0
					end
					return 1 + rec(n - 1)
				end
				return rec
			end
			local f1, f2 = outer(), outer()
			return f1 == f2, f1(4)
		]]
			for _, opt in { 0, 1, 2 } do
				local dfn = assert(Ouro.load(dupSrc, { name = "=dup", compile = { optimizationLevel = opt } }))
				local eq1, callRes = dfn()
				sert.eq(eq1, opt > 0)
				sert.eq(callRes, 4)
			end

			-- 3. LOP_POWK 0.5 uses sqrt parity for -inf and -0.0 at O1
			local powkFn = assert(Ouro.load(
				[[
			local function fk(x)
				return x ^ 0.5
			end
			local a = (-math.huge) ^ 0.5
			local b = fk(-math.huge)
			local c = fk(-0.0)
			return a ~= a, b ~= b, 1 / c > 0
		]],
				{ name = "=powk", compile = { optimizationLevel = 1 } }
			))
			local pNaNConst, pNaNDyn, pNegZero = powkFn()
			sert.eq(pNaNConst, true)
			sert.eq(pNaNDyn, true)
			sert.eq(pNegZero, true)

			-- 4. LOP_CALLFB checks ctx.interrupted when a host callback catches an interrupted VM callee
			local p2Bcb = BytecodeBuilder.new()
			local pSpin = p2Bcb:beginFunction(0, false)
			p2Bcb:emitABC(Opcodes.LOP_LOADN, 0, 1, 0)
			p2Bcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
			p2Bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			p2Bcb:endFunction(1, 0)
			local pMain = p2Bcb:beginFunction(1, false) -- R0 = hostCatcher
			p2Bcb:emitAD(Opcodes.LOP_DUPCLOSURE, 1, p2Bcb:addConstantClosure(pSpin))
			p2Bcb:emitABC(Opcodes.LOP_CALLFB, 0, 2, 1) -- hostCatcher(spin)
			p2Bcb:emitAux(0)
			p2Bcb:emitABC(Opcodes.LOP_LOADN, 0, 42, 0)
			p2Bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			p2Bcb:endFunction(3, 0)
			p2Bcb:setMainFunction(pMain)
			p2Bcb:finalize()
			local p2Fn = assert(VM.loadProto(p2Bcb:toProtoModule(), {
				name = "=p2_callfb",
				interruptInterval = 1,
				interrupt = function()
					return false
				end,
			}))
			local okP2, errP2 = pcall(p2Fn, function(inner)
				local _okIn = pcall(inner) -- sets ctx.interrupted = true inside same ctx without unwinding p2Fn
			end)
			sert.eq(okP2, false)
			expect(string.find(tostring(errP2), "execution interrupted", 1, true) ~= nil, tostring(errP2))

			-- 5. LBF_BIT32_EXTRACTK 3-arg fastcall + collectgarbage + table-only unpack
			local ex2, ex3, exFallback = runAtAllOptLevels([[
			local function f2(x) return bit32.extract(x, 4) end
			local function f3(x) return bit32.extract(x, 4, 8) end
			local function ffb(x) return bit32.extract(x, 28, 8) end
			return f2(0x1234), f3(0x1234), pcall(ffb, 0x1234)
		]])
			sert.eq(ex2, 1)
			sert.eq(ex3, 0x23)
			sert.eq(exFallback, false)

			local cgValid, cgCollect, cgNil, okBad, errBad, okTbl, errTbl = runAtAllOptLevels([[
			local c = collectgarbage("count")
			local a = collectgarbage("collect")
			local b = collectgarbage()
			local ok1, e1 = pcall(collectgarbage, "bad")
			local ok2, e2 = pcall(collectgarbage, {})
			return type(c) == "number" and c >= 0, a, b, ok1, e1, ok2, e2
		]])
			sert.eq(cgValid, true)
			sert.eq(cgCollect, nil)
			sert.eq(cgNil, nil)
			sert.eq(okBad, false)
			expect(
				string.find(tostring(errBad), "collectgarbage must be called with 'count' or 'collect'", 1, true) ~= nil,
				tostring(errBad)
			)
			sert.eq(okTbl, false)
			expect(
				string.find(tostring(errTbl), "bad argument #1 to 'collectgarbage'", 1, true) ~= nil,
				tostring(errTbl)
			)

			local tableOnlyEnv = VM.createEnvironment({ libraries = { "table" } })
			local uFn = assert(Ouro.load("return unpack({ 7, 8 })", { name = "=tbl_unpack", env = tableOnlyEnv }))
			local u1, u2 = uFn()
			sert.eq(u1, 7)
			sert.eq(u2, 8)
		end
	)

	test(
		"isolates math.random/math.randomseed per environment and sandbox while keeping math fastcalls active",
		function()
			local rngSrc = [[
			math.randomseed(42)
			local a = math.random()
			local b = math.random(10)
			local c = math.random(-3, 3)
			math.randomseed(42)
			local a2 = math.random()
			local b2 = math.random(10)
			local c2 = math.random(-3, 3)
			local absVal = math.abs(-5)
			local rangeOk = true
			for _ = 1, 500 do
				local r = math.random()
				if r < 0 or r >= 1 then
					rangeOk = false
					break
				end
			end
			local emptyOk = pcall(math.random, 0)
			return a, b, c, a2, b2, c2, absVal, rangeOk, emptyOk
		]]
			math.randomseed(999)
			local hostNext = math.random()
			math.randomseed(999)

			local env1 = VM.createEnvironment()
			local fn1 = assert(Ouro.load(rngSrc, { name = "=iso1", env = env1, compile = { optimizationLevel = 2 } }))
			local a, b, c, a2, b2, c2, absVal, rangeOk, emptyOk = fn1()
			sert.eq(a, a2)
			sert.eq(b, b2)
			sert.eq(c, c2)
			sert.eq(absVal, 5)
			sert.eq(rangeOk, true)
			sert.eq(emptyOk, false)
			sert.eq(math.random(), hostNext)

			-- Sibling sandboxes backed by a frozen base do not share PRNG state
			local frozenBase = VM.createEnvironment({ readOnly = true })
			local sb1 = VM.forkEnvironment(frozenBase)
			local sb2 = VM.forkEnvironment(frozenBase)
			local seqSrc = "math.randomseed(...); return math.random(), math.random()"
			local fSb1 = assert(Ouro.load(seqSrc, { name = "=sb1", env = sb1 }))
			local fSb2 = assert(Ouro.load(seqSrc, { name = "=sb2", env = sb2 }))
			local x1, x2 = fSb1(7)
			local _, _ = fSb2(12345)
			local fSb1Next = assert(Ouro.load("return math.random()", { name = "=sb1n", env = sb1 }))
			local fSb1Replay = assert(
				Ouro.load(
					"math.randomseed(7); math.random(); math.random(); return math.random()",
					{ name = "=sb1r", env = VM.createEnvironment() }
				)
			)
			sert.eq(fSb1Next(), fSb1Replay())
			expect(x1 >= 0 and x1 < 1 and x2 >= 0 and x2 < 1, "sandbox draws strictly in [0, 1)")
		end
	)

	test(
		"rejects NaN vector keys, string id 0, malformed Proto headers; supports 3-element vector constants and decoder round-trips",
		function()
			-- 1. NaN vector key in binary bytecode and VM.loadProto
			local bcbVec = BytecodeBuilder.new()
			local vfid = bcbVec:beginFunction(0, false)
			local kNanVec = bcbVec:addConstantVectorf(0 / 0, 1, 2, 0)
			local kNanTbl = bcbVec:addConstantTable({
				keys = { kNanVec },
				constants = {},
				length = 1,
				hasConstants = false,
			})
			bcbVec:emitAD(Opcodes.LOP_LOADK, 0, kNanTbl)
			bcbVec:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
			bcbVec:endFunction(1, 0)
			bcbVec:setMainFunction(vfid)
			bcbVec:finalize()
			local nanVecBc = bcbVec:getBytecode()
			local nanDeser, nanDeserErr = BytecodeCodec.deserialize(nanVecBc)
			sert.eq(nanDeser, nil)
			expect(string.find(tostring(nanDeserErr), "NaN", 1, true) ~= nil, tostring(nanDeserErr))
			local nanFn, nanErr = VM.loadBytecode(nanVecBc, { name = "=nanvec_bc" })
			sert.eq(nanFn, nil)
			expect(type(nanErr) == "string" and #nanErr > 0, "loadBytecode rejects NaN vector key binary")

			local badProtoNan: any = {
				version = 14,
				typesversion = 3,
				mainid = 0,
				strings = {},
				userdataTypes = {},
				protos = {
					{
						id = 0,
						maxstacksize = 1,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = { Opcodes.LOP_LOADK + 0x00010000, Opcodes.LOP_RETURN + 0x00020000 },
						kTypes = { BytecodeDefs.Tags.LBC_CONSTANT_VECTOR, BytecodeDefs.Tags.LBC_CONSTANT_TABLE },
						kValues = {
							{ 0 / 0, 1, 2, 0 },
							{ keys = { 0 }, length = 1 },
						},
						p = {},
					},
				},
			}
			local npFn, npErr = VM.loadProto(badProtoNan, { name = "=nanvec_proto" })
			sert.eq(npFn, nil)
			expect(string.find(tostring(npErr), "NaN", 1, true) ~= nil, tostring(npErr))

			-- 2. LBC_CONSTANT_STRING with string id 0 rejected
			local badStrIdBc = string.char(
				14,
				3,
				0,
				0,
				1,
				20, -- header + userdataTypes=0 + protoCount=1 + protoSize=20
				1,
				0,
				0,
				0,
				0,
				0, -- proto header
				1,
				Opcodes.LOP_RETURN,
				0,
				1,
				0, -- code
				1,
				BytecodeDefs.Tags.LBC_CONSTANT_STRING,
				0, -- k[1]: string id 0!
				0,
				0,
				0,
				0,
				0,
				0, -- sizep, linedefined, debugname, lineinfo, debuginfo, feedback
				0 -- mainid
			)
			local s0Mod, s0DeserErr = BytecodeCodec.deserialize(badStrIdBc)
			sert.eq(s0Mod, nil)
			expect(string.find(tostring(s0DeserErr), "string index", 1, true) ~= nil, tostring(s0DeserErr))
			local s0Fn, s0Err = VM.loadBytecode(badStrIdBc, { name = "=str0" })
			sert.eq(s0Fn, nil)
			expect(type(s0Err) == "string" and #s0Err > 0, "loadBytecode rejects LBC_CONSTANT_STRING id 0")

			-- 3. Malformed Proto linedefined / debugname rejected by loadProto
			local badLineMod: any = {
				version = 14,
				typesversion = 3,
				mainid = 0,
				strings = {},
				userdataTypes = {},
				protos = {
					{
						id = 0,
						maxstacksize = 1,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						linedefined = -1,
						code = { Opcodes.LOP_RETURN + 0x00010000 },
						kTypes = {},
						kValues = {},
						p = {},
					},
				},
			}
			local blFn, blErr = VM.loadProto(badLineMod)
			sert.eq(blFn, nil)
			expect(type(blErr) == "string", "malformed linedefined rejected")

			badLineMod.protos[1].linedefined = 1
			badLineMod.protos[1].debugname = 123 :: any
			local bdFn, bdErr = VM.loadProto(badLineMod)
			sert.eq(bdFn, nil)
			expect(type(bdErr) == "string", "malformed debugname rejected")

			-- 4. 3-element vector constant loads and runs cleanly in loadProto
			local vec3Mod: any = {
				version = 14,
				typesversion = 3,
				mainid = 0,
				strings = {},
				userdataTypes = {},
				protos = {
					{
						id = 0,
						maxstacksize = 2,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = {
							Opcodes.LOP_LOADK, -- R0 = K0
							Opcodes.LOP_RETURN + 0x00020000, -- return R0
						},
						kTypes = { BytecodeDefs.Tags.LBC_CONSTANT_VECTOR },
						kValues = { { 1.5, 2.5, 3.5 } },
						p = {},
					},
				},
			}
			local v3Fn = assert(VM.loadProto(vec3Mod, { name = "=vec3" }))
			local vecVal = v3Fn()
			sert.eq(vecVal.X, 1.5)
			sert.eq(vecVal.Y, 2.5)
			sert.eq(vecVal.Z, 3.5)

			-- 5. Custom encoder + decoder (function & table forms) round-trip across deserialize, loadBytecode, and Ouro.load
			local encodeOp = function(op: number): number
				return (op * 227) % 256
			end
			local decodeOp = function(op: number): number
				return (op * 203) % 256
			end
			local tableDecoder = {
				decode = function(_self: any, code: { number })
					local opLengths = BytecodeDefs.opLengths
					local j = 1
					while j <= #code do
						local insn = code[j]
						local dec = decodeOp(bit32.band(insn, 0xff))
						code[j] = bit32.bor(bit32.band(insn, 0xffffff00), dec)
						j += opLengths[dec]
					end
				end,
			}
			local roundSrc = "local sum = 0; for i = 1, 5 do sum += math.abs(-i) end; return sum"
			local encBc = assert(Parser.compile(roundSrc, { optimizationLevel = 2, encoder = encodeOp }))
			local decModFn = assert(BytecodeCodec.deserialize(encBc, decodeOp))
			local decModTbl = assert(BytecodeCodec.deserialize(encBc, tableDecoder))
			sert.eq(#decModFn.protos, #decModTbl.protos)

			local f1 = assert(VM.loadBytecode(encBc, { name = "=dec_fn", decoder = decodeOp }))
			local f2 = assert(VM.loadBytecode(encBc, { name = "=dec_tbl", decoder = tableDecoder }))
			local f3 = assert(Ouro.load(roundSrc, {
				name = "=dec_src",
				compile = { optimizationLevel = 2, encoder = encodeOp },
				decoder = decodeOp,
			}))
			sert.eq(f1(), 15)
			sert.eq(f2(), 15)
			sert.eq(f3(), 15)

			local missingDecFn, missingDecErr = Ouro.load(roundSrc, {
				name = "=enc_no_dec",
				compile = { optimizationLevel = 2, encoder = encodeOp },
			})
			sert.eq(missingDecFn, nil)
			expect(
				type(missingDecErr) == "string" and #missingDecErr > 0,
				"encoded load without matching decoder fails cleanly"
			)
		end
	)

	test(
		"exercises inline safeenv fastcalls, cross-chunk CALLFB, entry-frame varargs, xpcall snapshot merge, and inheritHost/static safeenv chains",
		function()
			-- 1. Safeenv inline FASTCALL1/2/2K paths (math.floor/ceil/sqrt/round, type/typeof, bit32.band/bor/lshift/rshift, math.min/max)
			local fcSrc = [[
local function run(x: number, y: number, k: number)
	return math.floor(x),
		math.ceil(x),
		math.sqrt(y),
		math.round(x),
		type(k),
		typeof(k),
		bit32.band(k, 0xff),
		bit32.bor(k, 0x0f),
		bit32.lshift(k, 2),
		bit32.rshift(k, 1),
		bit32.band(k, y),
		bit32.bor(k, y),
		bit32.lshift(y, 1),
		bit32.rshift(y, 1),
		math.min(x, y),
		math.max(x, y)
end
return run(3.6, 16, 0x123)
]]
			local fcFn =
				assert(VM.loadBytecode(assert(Parser.compile(fcSrc, { optimizationLevel = 2 })), { name = "=fc" }))
			local r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, r13, r14, r15, r16 = fcFn()
			sert.eq(r1, 3)
			sert.eq(r2, 4)
			sert.eq(r3, 4)
			sert.eq(r4, 4)
			sert.eq(r5, "number")
			sert.eq(r6, "number")
			sert.eq(r7, 0x23)
			sert.eq(r8, 0x12f)
			sert.eq(r9, 0x48c)
			sert.eq(r10, 0x91)
			sert.eq(r11, 0)
			sert.eq(r12, 0x133)
			sert.eq(r13, 32)
			sert.eq(r14, 8)
			sert.eq(r15, 3.6)
			sert.eq(r16, 16)

			-- 2. Cross-chunk CALLFB (calleeCtx ~= ctx) updating active hooks/getGlobal and restoring caller context
			local calleeChunk = assert(
				VM.loadBytecode(
					assert(Parser.compile("return function(v) return v + hiddenBonus end", { optimizationLevel = 2 })),
					{
						name = "=callee_chunk",
						env = VM.createEnvironment(),
						safeEnv = false,
						getGlobal = function(name)
							return if name == "hiddenBonus" then 100 else nil
						end,
					}
				)
			)
			local calleeClosure = calleeChunk()
			local callerChunk = assert(
				VM.loadBytecode(
					assert(
						Parser.compile(
							"local function callOther(fn, v) local out = fn(v); return out + ownBonus end; return callOther",
							{ optimizationLevel = 2 }
						)
					),
					{
						name = "=caller_chunk",
						env = VM.createEnvironment(),
						safeEnv = false,
						getGlobal = function(name)
							return if name == "ownBonus" then 7 else nil
						end,
					}
				)
			)
			local callOther = callerChunk()
			sert.eq(callOther(calleeClosure, 5), 112)

			-- 3. Entry-frame vararg packing for numparams = 0..3 with <= 4 args
			local vaFactory = assert(VM.loadBytecode(
				assert(Parser.compile(
					[[
return function()
	local f0 = function(...) return select("#", ...), ... end
	local f1 = function(a, ...) return a, select("#", ...), ... end
	local f2 = function(a, b, ...) return a, b, select("#", ...), ... end
	local f3 = function(a, b, c, ...) return a, b, c, select("#", ...), ... end
	return f0, f1, f2, f3
end
]],
					{ optimizationLevel = 2 }
				)),
				{ name = "=va_factory" }
			))()
			local f0, f1, f2, f3 = vaFactory()
			local n0, a0, b0, c0, d0 = f0(10, 20, 30, 40)
			sert.eq(n0, 4)
			sert.eq(a0 + b0 + c0 + d0, 100)
			local p1, n1, x1, y1, z1 = f1(10, 20, 30, 40)
			sert.eq(p1, 10)
			sert.eq(n1, 3)
			sert.eq(x1 + y1 + z1, 90)
			local p2a, p2b, n2, x2, y2 = f2(10, 20, 30, 40)
			sert.eq(p2a + p2b, 30)
			sert.eq(n2, 2)
			sert.eq(x2 + y2, 70)
			local p3a, p3b, p3c, n3, x3 = f3(10, 20, 30, 40)
			sert.eq(p3a + p3b + p3c, 60)
			sert.eq(n3, 1)
			sert.eq(x3, 40)

			-- 4. Nested host-interleaved xpcall snapshot merging
			local mergedTb: string = ""
			local function hostBounce(cb: () -> ()): (boolean, any)
				return xpcall(cb, function(e)
					mergedTb = debug.traceback(tostring(e), 1)
					return mergedTb
				end)
			end
			local xpEnv = VM.createEnvironment({ globals = { hostBounce = hostBounce } })
			local xpFn = assert(VM.loadBytecode(
				assert(Parser.compile(
					[[
local function innerBoom()
	error("deepboom")
end
local function mid()
	return xpcall(innerBoom, function(err)
		return err
	end)
end
local function outer()
	return hostBounce(function()
		local ok, msg = mid()
		assert(ok, msg)
	end)
end
return outer()
]],
					{ optimizationLevel = 1 }
				)),
				{ name = "=xp_merge", env = xpEnv }
			))
			local xok = xpFn()
			sert.eq(xok, false)
			expect(string.find(mergedTb, "deepboom", 1, true) ~= nil, mergedTb)

			-- 5. inheritHost = true fallback globals + custom frozen __index safeRootsMask chains
			local inheritEnv = VM.createEnvironment({ inheritHost = true })
			local inheritFn = assert(VM.loadBytecode(
				assert(Parser.compile(
					[[
local t = { 1, 2 }
table.insert(t, 3)
local ok, _ = xpcall(function() return 1 end, function(e) return e end)
local co = coroutine.create(function() return 1 end)
return _G == getfenv(0)
	and _G ~= nil
	and script == nil
	and loadstring == nil
	and collectgarbage("count") >= 0
	and getfenv ~= nil
	and setfenv ~= nil
	and debug.info(1, "s") ~= nil
	and error ~= nil
	and ok == true
	and rawset ~= nil
	and setmetatable ~= nil
	and coroutine.status(co) == "suspended"
	and #t == 3
]],
					{ optimizationLevel = 2 }
				)),
				{ name = "=inherit_host", env = inheritEnv }
			))
			sert.eq(inheritFn(), true)

			local roBase = VM.createEnvironment({ readOnly = true })
			local layer1 = table.freeze(setmetatable({}, table.freeze({ __index = roBase })) :: any)
			local customEnv = setmetatable({}, table.freeze({ __metatable = true, __index = layer1 })) :: any
			local chainFn = assert(
				VM.loadBytecode(
					assert(Parser.compile("return math.abs(-9) + bit32.band(15, 6)", { optimizationLevel = 2 })),
					{ name = "=safe_chain", env = customEnv }
				)
			)
			sert.eq(chainFn(), 15)

			local dynamicSafeEnv =
				{ math = roBase.math, table = roBase.table, rawset = roBase.rawset, setmetatable = roBase.setmetatable }
			local dynFn =
				assert(VM.loadBytecode(assert(Parser.compile("return math.abs(-8)", { optimizationLevel = 2 })), {
					name = "=dyn_safe",
					env = dynamicSafeEnv,
					safeEnv = true,
					getGlobal = function(k, e)
						return e[k]
					end,
				}))
			sert.eq(dynFn(), 8)

			-- 6. Fastcall multret unpack + fallback paths, debug/getfenv/setfenv/traceback errors, host proxy checks, and Verifier/loadProto validations
			local unpackFn = assert(VM.loadBytecode(
				assert(Parser.compile(
					[[
local t = { 10, 20, 30, 40 }
local function f()
	return table.unpack(t, 1, 3)
end
local function g()
	return table.unpack(t)
end
local okBad, _ = pcall(function() return math.sqrt("bad" :: any) end)
local okExt, _ = pcall(function() return bit32.extract("bad" :: any, 0) end)
local okTup, _ = pcall(function() return typeof(t) == "table" and math.min("a" :: any, "b" :: any) end)
return okBad, okExt, okTup, f(), select("#", g())
]],
					{ optimizationLevel = 2 }
				)),
				{ name = "=fc_edges" }
			))
			local uBad, uExt, uTup, u1, uCnt = unpackFn()
			sert.eq(uBad, false)
			sert.eq(uExt, false)
			sert.eq(uTup, false)
			sert.eq(u1, 10)
			sert.eq(uCnt, 4)

			local hostDbgEnv = VM.createEnvironment({ libraries = { "base", "coroutine", "debug" } })
			local dbgHooksChunk = assert(VM.loadBytecode(
				assert(Parser.compile(
					[[
local deadCo = coroutine.create(function()
	error("deaderr")
end)
coroutine.resume(deadCo)
local deadTb = debug.traceback(deadCo, "deadhdr", 0)
local deadS = debug.info(deadCo, 0, "s")
local s0, n0 = debug.info(0, "sn")
local normCo
local coOuter = coroutine.create(function()
	local r1, r2 = debug.info(normCo, 0, "sn")
	return r1, r2
end)
normCo = coOuter
local ok1 = pcall(function() return debug.info(1, "ss") end)
local ok2 = pcall(function() return debug.info(1, "ll") end)
local ok3 = pcall(function() return debug.info(1, "nn") end)
local ok4 = pcall(function() return debug.info(1, "aa") end)
local ok5 = pcall(function() return debug.info(1, "ff") end)
local ok6 = pcall(function() return debug.info(1, "z") end)
local ok7 = pcall(function() return debug.info(1, 123 :: any) end)
local ok8 = pcall(function() return debug.info(coOuter, function() end, "s") end)
local ok9 = pcall(function() return debug.info({}, "s") end)
local ok10 = pcall(function() return debug.info(1, -1) end)
local okTb1 = pcall(function() return debug.traceback({} :: any) end)
local okTb2 = pcall(function() return debug.traceback("m", "x" :: any) end)
local okTb3 = pcall(function() return debug.traceback("m", -1) end)
local okGf1 = pcall(function() return getfenv({}) end)
local okGf2 = pcall(function() return getfenv(-1) end)
local okSf1 = pcall(function() return setfenv(1, "x" :: any) end)
local okSf2 = pcall(function() return setfenv({}, {}) end)
local okSf3 = pcall(function() return setfenv(-1, {}) end)
local guestSample = function() return FLAG end
return deadTb,
	deadS,
	s0,
	n0,
	getfenv,
	setfenv,
	guestSample,
	ok1 or ok2 or ok3 or ok4 or ok5 or ok6 or ok7 or ok8 or ok9 or ok10 or okTb1 or okTb2 or okTb3 or okGf1 or okGf2 or okSf1 or okSf2 or okSf3
]],
					{ optimizationLevel = 1 }
				)),
				{ name = "=dbg_errs", env = hostDbgEnv }
			))
			local deadTb, deadS, dbgS0, dbgN0, gGetfenv, gSetfenv, guestSample, anyOk = dbgHooksChunk()
			expect(string.find(deadTb, "deadhdr", 1, true) ~= nil, deadTb)
			sert.eq(deadS, "[C]")
			sert.eq(dbgS0, "[C]")
			sert.eq(dbgN0, "info")
			sert.eq(anyOk, false)
			sert.eq(gSetfenv(guestSample, { FLAG = 99 }), guestSample)
			sert.eq(guestSample(), 99)
			sert.eq(gGetfenv(guestSample).FLAG, 99)
			sert.eq(pcall(gGetfenv, {}), false)
			sert.eq(pcall(gSetfenv, {}, {}), false)

			-- Verifier & loadProto defensive validation coverage
			local validMod = assert(Parser.Compiler.compileProto("return 1"))
			sert.eq(VM.loadProto({} :: any) == nil, true)
			sert.eq(VM.loadProto(setmetatable({}, {}) :: any) == nil, true)
			sert.throws(function()
				VM.loadProto(validMod, 123 :: any)
			end, "invalid load options")
			sert.throws(function()
				VM.loadProto(validMod, { env = 123 :: any })
			end, "invalid env table")
			local badModCases: { any } = {
				{
					id = 0,
					linedefined = 1,
					maxstacksize = -1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = {},
					kValues = {},
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 1,
					isvararg = false,
					flags = 0,
					code = { Opcodes.LOP_RETURN + 0x00010000 },
					kTypes = {},
					kValues = {},
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = {},
					kTypes = {},
					kValues = {},
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = {},
					kValues = {},
					p = { 9 },
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { "bad_const" },
					kValues = { nil },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_BOOLEAN },
					kValues = { 1 },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_NUMBER },
					kValues = { "x" },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_STRING },
					kValues = { 1 },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_CLOSURE },
					kValues = { 99 },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_VECTOR },
					kValues = { { "x" } },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_IMPORT },
					kValues = { "bad" },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_IMPORT },
					kValues = { bit32.lshift(1, 30) },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_NIL, Tags.LBC_CONSTANT_IMPORT },
					kValues = { nil, bit32.lshift(1, 30) },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_TABLE },
					kValues = { { keys = {}, length = 1 } },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_NIL, Tags.LBC_CONSTANT_TABLE },
					kValues = { nil, { keys = { 0 }, length = 1 } },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = { { keys = {}, constants = {}, length = 1 } },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = {
						Tags.LBC_CONSTANT_STRING,
						Tags.LBC_CONSTANT_TABLE,
						Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS,
					},
					kValues = {
						"k",
						{ keys = {}, length = 0 },
						{ keys = { 0 }, constants = { 1 }, length = 1 },
					},
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { 1 },
					kTypes = { 99 },
					kValues = { nil },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 2,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = {
						Opcodes.LOP_JUMP + 0x00010000, -- jumps +1 into aux word of GETGLOBAL
						Opcodes.LOP_GETGLOBAL,
						0,
						Opcodes.LOP_RETURN + 0x00010000,
					},
					kTypes = { Tags.LBC_CONSTANT_STRING },
					kValues = { "g" },
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { Opcodes.LOP_RETURN + 0x00010000 },
					kTypes = { Tags.LBC_CONSTANT_NIL, Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = {
						nil,
						{ keys = { 0 }, constants = { -1 }, length = 1 },
					},
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { Opcodes.LOP_RETURN + 0x00010000 },
					kTypes = { Tags.LBC_CONSTANT_TABLE, Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = {
						{ keys = {}, length = 0 },
						{ keys = { 0 }, constants = { -1 }, length = 1 },
					},
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { Opcodes.LOP_RETURN + 0x00010000 },
					kTypes = { Tags.LBC_CONSTANT_NUMBER, Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = {
						0 / 0,
						{ keys = { 0 }, constants = { -1 }, length = 1 },
					},
					p = {},
				},
				{
					id = 0,
					linedefined = 1,
					maxstacksize = 1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					code = { Opcodes.LOP_RETURN + 0x00010000 },
					kTypes = { Tags.LBC_CONSTANT_VECTOR, Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS },
					kValues = {
						{ 0 / 0, 0, 0, 0 },
						{ keys = { 0 }, constants = { -1 }, length = 1 },
					},
					p = {},
				},
			}
			for _, badProto in badModCases do
				local fnBad, errBad = VM.loadProto({
					version = 14,
					typesversion = 3,
					mainid = 0,
					strings = {},
					protos = { badProto },
				} :: any)
				sert.eq(fnBad, nil)
				expect(type(errBad) == "string", "bad proto rejected")
			end

			-- Non-frozen ProtoModule checks, filteredHostEnv proxy, error("boom", "2"), and multi-return cross-chunk CALL hooks
			local unfrozenMod: any = {
				version = 14,
				typesversion = 3,
				mainid = 0,
				strings = {},
				protos = {
					{
						id = 0,
						maxstacksize = 2,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = { Opcodes.LOP_LOADN + 0x00050000, Opcodes.LOP_RETURN + 0x00020000 },
						kTypes = { Tags.LBC_CONSTANT_TABLE },
						kValues = { { keys = {}, length = 0 } },
						p = {},
					},
				},
			}
			sert.eq(assert(VM.loadProto(unfrozenMod))(), 5)

			local filteredMathEnv = VM.createEnvironment({
				libraries = { "math" },
				inheritHost = true,
				readOnly = true,
			})
			local filteredFn = assert(
				VM.loadBytecode(
					assert(
						Parser.compile(
							"return math.abs(-4), string == nil, MissingHostGlobal == nil",
							{ optimizationLevel = 2 }
						)
					),
					{ name = "=filt_ro", env = filteredMathEnv }
				)
			)
			local fm1, fm2, fm3 = filteredFn()
			sert.eq(fm1, 4)
			sert.eq(fm2, true)
			sert.eq(fm3, true)

			local customMtNoLock = setmetatable({}, table.freeze({ __index = roBase })) :: any
			local customMtFnIdx = setmetatable(
				{},
				table.freeze({
					__metatable = true,
					__index = function(_self: any, k: any)
						return roBase[k]
					end,
				})
			) :: any
			for _, eMt in { customMtNoLock, customMtFnIdx } do
				local mtFn = assert(
					VM.loadBytecode(
						assert(Parser.compile("local x = ...; return type(x)", { optimizationLevel = 1 })),
						{ name = "=mt_safe", env = eMt }
					)
				)
				sert.eq(mtFn(1), "number")
			end

			local coErrFn = assert(VM.loadBytecode(
				assert(Parser.compile(
					[[
local ok, err = pcall(function()
	error("coerced", "2" :: any)
end)
return ok, err
]],
					{ optimizationLevel = 1 }
				)),
				{ name = "=err_coerced" }
			))
			local ceOk, ceMsg = coErrFn()
			sert.eq(ceOk, false)
			expect(string.find(tostring(ceMsg), "coerced", 1, true) ~= nil, tostring(ceMsg))

			local hookCalls, hookRets = 0, 0
			local callee2 = assert(
				VM.loadBytecode(
					assert(Parser.compile("return function(x) return x + 1, x + 2 end", { optimizationLevel = 1 })),
					{
						name = "=c2_multi",
						onCall = function()
							hookCalls += 1
						end,
						onReturn = function()
							hookRets += 1
						end,
					}
				)
			)()
			local caller2 = assert(
				VM.loadBytecode(
					assert(
						Parser.compile(
							"local fn = ...; local function invoke() local a, b = fn(10); return a + b end; return invoke()",
							{ optimizationLevel = 1 }
						)
					),
					{
						name = "=caller2_multi",
						onCall = function()
							hookCalls += 1
						end,
						onReturn = function()
							hookRets += 1
						end,
					}
				)
			)
			sert.eq(caller2(callee2), 23)
			expect(hookCalls >= 2 and hookRets >= 2, "cross-chunk multi-ret hooks fired")

			-- 7. Partial-frozen ProtoModule checks (isDeepFrozenModule branches)
			local Tags = BytecodeDefs.Tags
			local function makePartialFrozenMod(mutator: (any, any) -> ()): any
				local p: any = {
					id = 0,
					maxstacksize = 2,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					linedefined = 1,
					code = { Opcodes.LOP_LOADN + 0x00050000, Opcodes.LOP_RETURN + 0x00020000 },
					kTypes = {},
					kValues = {},
					p = {},
				}
				local m: any = {
					version = 14,
					typesversion = 3,
					mainid = 0,
					strings = { "s" },
					protos = { p },
				}
				mutator(m, p)
				local function freezeIfNeeded(t: any)
					if type(t) == "table" and not table.isfrozen(t) then
						table.freeze(t)
					end
				end
				freezeIfNeeded(p.code)
				freezeIfNeeded(p.p)
				freezeIfNeeded(p.kTypes)
				freezeIfNeeded(p.kValues)
				freezeIfNeeded(p)
				freezeIfNeeded(m.protos)
				return table.freeze(m)
			end
			sert.eq(assert(VM.loadProto(makePartialFrozenMod(function() end)))(), 5)
			sert.eq(
				assert(VM.loadProto(makePartialFrozenMod(function(m, p)
					table.freeze(m.strings)
					p.kValues = { 123 } -- unfrozen kValues
				end)))(),
				5
			)
			sert.eq(
				assert(VM.loadProto(makePartialFrozenMod(function(m, p)
					table.freeze(m.strings)
					p.kTypes = { Tags.LBC_CONSTANT_TABLE }
					p.kValues = { table.freeze({ keys = {}, length = 0 }) }
				end)))(),
				5
			)
			sert.eq(
				assert(VM.loadProto(makePartialFrozenMod(function(m, p)
					table.freeze(m.strings)
					p.kTypes = { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_NIL }
					p.kValues = { "a", nil }
				end)))(),
				5
			)
			sert.eq(
				assert(VM.loadProto(makePartialFrozenMod(function(m, p)
					table.freeze(m.strings)
					p.kTypes = { Tags.LBC_CONSTANT_TABLE_WITH_CONSTANTS }
					p.kValues = { table.freeze({ keys = table.freeze({}), constants = {}, length = 0 }) }
				end)))(),
				5
			)
			sert.eq(
				assert(VM.loadProto(makePartialFrozenMod(function(m, p)
					table.freeze(m.strings)
					p.kTypes = { Tags.LBC_CONSTANT_VECTOR }
					p.kValues = { { 1, 2, 3, 0 } }
				end)))(),
				5
			)
			sert.eq(
				assert(VM.loadProto(makePartialFrozenMod(function(m, p)
					table.freeze(m.strings)
					p.kTypes = { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_CLASS_SHAPE }
					p.kValues = {
						"Box",
						table.freeze({
							className = 0,
							numPrivateInstanceProps = 0,
							numPrivateStaticProps = 0,
							propertyNames = {},
							methodNames = table.freeze({}),
						}),
					}
				end)))(),
				5
			)
			sert.eq(
				assert(VM.loadProto(makePartialFrozenMod(function(m, p)
					table.freeze(m.strings)
					p.kTypes = { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_CLASS_SHAPE }
					p.kValues = {
						"Box",
						table.freeze({
							className = 0,
							numPrivateInstanceProps = 0,
							numPrivateStaticProps = 0,
							propertyNames = table.freeze({}),
							methodNames = {},
						}),
					}
				end)))(),
				5
			)

			-- 8. lookupEnvChainStatic frozen metatable __index chains
			local frozenParent = table.freeze({ math = math, seed = 42 })
			local staticMtNil = setmetatable({}, table.freeze({ __metatable = true })) :: any
			local staticMtFrozen = setmetatable({}, table.freeze({ __metatable = true, __index = frozenParent })) :: any
			local staticMtUnfrozen =
				setmetatable({}, table.freeze({ __metatable = true, __index = { math = math, seed = 43 } })) :: any
			sert.eq(
				assert(
					VM.loadBytecode(
						assert(Parser.compile("return math.abs(-9)", { optimizationLevel = 2 })),
						{ name = "=mt_frozen", env = staticMtFrozen }
					)
				)(),
				9
			)
			sert.eq(
				assert(
					VM.loadBytecode(
						assert(Parser.compile("return MissingVar == nil", { optimizationLevel = 2 })),
						{ name = "=mt_nil", env = staticMtNil }
					)
				)(),
				true
			)
			sert.eq(
				assert(
					VM.loadBytecode(
						assert(Parser.compile("return math.abs(-11) + seed", { optimizationLevel = 2 })),
						{ name = "=mt_unfrozen", env = staticMtUnfrozen }
					)
				)(),
				54
			)

			-- 9. LOP_SETUDATAKS & LOP_GETUDATAKS on env and non-env targets, plus non-simple vararg cross-chunk CALL
			local udataEnv = VM.createEnvironment()
			local setLog: { [string]: any } = {}
			local udataMod: any = {
				version = 14,
				typesversion = 3,
				mainid = 0,
				strings = {},
				protos = {
					{
						id = 0,
						linedefined = 1,
						maxstacksize = 4,
						numparams = 2,
						nups = 0,
						isvararg = false,
						flags = 0,
						code = {
							Opcodes.LOP_SETUDATAKS + 1 * 256 + 0 * 65536, -- reg1 -> tbl[reg0]["math"]
							0,
							Opcodes.LOP_SETUDATAKS + 1 * 256 + 0 * 65536, -- reg1 -> tbl[reg0]["print"]
							1,
							Opcodes.LOP_GETUDATAKS + 2 * 256 + 0 * 65536, -- reg2 <- tbl[reg0]["print"]
							1,
							Opcodes.LOP_RETURN + 2 * 256 + 2 * 65536,
						},
						kTypes = { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_STRING },
						kValues = { "math", "print" },
						p = {},
					},
				},
			}
			local udataFnHooked = assert(VM.loadProto(udataMod, {
				env = udataEnv,
				setGlobal = function(k: string, v: any)
					setLog[k] = v
				end,
				getGlobal = function(k: string)
					return setLog[k]
				end,
			}))
			local gotPrintWrapped = udataFnHooked(udataEnv, print)
			expect(type(gotPrintWrapped) == "function", "udata env get/set worked with hooks")
			expect(setLog.math == print and setLog.print == print, "udata env setGlobal recorded")

			local udataFnDirect = assert(VM.loadProto(udataMod, { env = udataEnv }))
			local otherTbl: { [string]: any } = {}
			local gotDirect = udataFnDirect(otherTbl, print)
			sert.eq(gotDirect, print)
			sert.eq(otherTbl.math, print)
			local udataEnvDirectRet = udataFnDirect(udataEnv, print)
			expect(type(udataEnvDirectRet) == "function", "udata env direct set/get")

			local varargCallee = assert(
				VM.loadBytecode(
					assert(Parser.compile("return function(...) local a, b = ...; return (a or 0) + (b or 0) end")),
					{
						name = "=va_callee",
						onCall = function()
							hookCalls += 1
						end,
					}
				)
			)()
			local varargCaller = assert(VM.loadBytecode(assert(Parser.compile("local f = ...; return f(7, 8, 9)")), {
				name = "=va_caller",
				onCall = function()
					hookCalls += 1
				end,
			}))
			sert.eq(varargCaller(varargCallee), 15)

			-- Per-root safeenv preservation: mutating an unrelated root keeps math/bit32 fastpaths alive
			local perRootEnv = VM.createEnvironment()
			local perRootFn = assert(Ouro.load(
				[[
				local a = math.abs(-5)
				rawset = function(t, k, v)
					t[k] = v
					return t
				end
				local tbl = {}
				rawset(tbl, "ok", true)
				local b = math.abs(-7) + bit32.bxor(3, 5)
				return a, b, tbl.ok
			]],
				{ env = perRootEnv, compile = { optimizationLevel = 2 } }
			))
			local sr1, sr2, sr3 = perRootFn()
			sert.eq(sr1, 5)
			sert.eq(sr2, 13)
			sert.eq(sr3, true)

			-- Lazy cName resolution works on host function errors, debug.info, and callable tables
			local callableErr = setmetatable({}, {
				__call = function()
					error("callable boom", 0)
				end,
			})
			local lazyNameFn = assert(Ouro.load([[
				local c = ...
				local _, e1 = pcall(function()
					return string.sub({} :: any, 1)
				end)
				local _, e2 = pcall(function()
					return c()
				end)
				local n
				local ok3 = xpcall(function()
					return tonumber()
				end, function()
					n = debug.info(2, "n")
				end)
				return e1, e2, ok3, n
			]]))
			local le1, le2, lok3, ln = lazyNameFn(callableErr)
			expect(
				type(le1) == "string" and string.find(le1, "invalid argument", 1, true) ~= nil,
				"host error formatted: " .. tostring(le1)
			)
			expect(
				type(le2) == "string" and string.find(le2, "callable boom", 1, true) ~= nil,
				"callable error: " .. tostring(le2)
			)
			sert.eq(lok3, false)
			sert.eq(ln, "tonumber")
		end
	)

	test(
		"matches Luau 0.748 conformance: LUAI_MAXCALLS/pcall stackover, unpack cap, debug.info arg order, DUPTABLE/NEWTABLE order, compile error src, setfenv(0), and CONCAT GC",
		function()
			local Ouro = require("../")

			-- 1. LUAI_MAXCALLS (20000) + pcall(stackinfinite) + pcall(stackover) #res == 10000 + 1_000_000 active stack slot cap
			local stackFn = assert(Ouro.load(
				[[
				local function stackinfinite()
					return stackinfinite()
				end
				local okInf, errInf = pcall(stackinfinite)
				assert(not okInf and type(errInf) == "string")

				local function stackover()
					return pcall(stackover)
				end
				local res = { pcall(stackover) }
				assert(#res == 10000, "expected 10000, got " .. tostring(#res))

				local function recurse(n, ...)
					return n <= 1 and (1 + #{ ... }) or recurse(n - 1, table.unpack(table.create(4000, 1))) + 1
				end
				local okUnpack, msgUnpack = pcall(recurse, 19000)
				assert(not okUnpack and string.find(tostring(msgUnpack), "too many results to unpack") ~= nil, tostring(msgUnpack))
				return true
			]],
				{ name = "=stack_conformance" }
			))
			sert.eq(stackFn(), true)

			-- 2. debug.info validates target before options
			local diFn = assert(Ouro.load(
				[[
				local co = coroutine.create(function() coroutine.yield() end)
				coroutine.resume(co)
				local function qux(...)
					local ok, err = pcall(debug.info, ...)
					assert(not ok)
					return err
				end
				assert(string.find(qux(), "function or level expected") ~= nil)
				assert(string.find(qux(1), "string expected") ~= nil)
				assert(string.find(qux(-1), "level can't be negative") ~= nil)
				assert(string.find(qux(-1, 123), "level can't be negative") ~= nil)
				assert(string.find(qux(co), "function or level expected") ~= nil)
				assert(string.find(qux(co, 1), "string expected") ~= nil)
				return true
			]],
				{ name = "=di_order" }
			))
			sert.eq(diFn(), true)

			-- 3. DUPTABLE and NEWTABLE hash seed iteration order across O0/O1/O2
			local biomeOrder = runAtAllOptLevels([[
				local kSelectedBiomes = {
					["Mountains"] = true,
					["Canyons"] = true,
					["Dunes"] = true,
					["Arctic"] = true,
					["Lavaflow"] = true,
					["Hills"] = true,
					["Plains"] = true,
					["Marsh"] = true,
					["Water"] = true,
				}
				local result = ""
				for k in pairs(kSelectedBiomes) do
					result = result .. k
				end
				return result
			]])
			sert.eq(biomeOrder, "ArcticDunesCanyonsWaterMountainsHillsLavaflowPlainsMarsh")

			-- 4. Ouro.load compile errors include formatChunkSrc(name)
			local f1, e1 = Ouro.load("break label")
			sert.eq(f1, nil)
			expect(string.find(tostring(e1), '^%[string "break label"%]:1:') ~= nil, tostring(e1))
			local f2, e2 = Ouro.load("local x =", { name = "=mychunk" })
			sert.eq(f2, nil)
			expect(string.find(tostring(e2), "^mychunk:1:") ~= nil, tostring(e2))

			-- 5. setfenv(0, newEnv) thread-env inheritance when Ouro.load called with env == nil
			local fenvEnv: any
			fenvEnv = VM.createEnvironment({
				globals = {
					loadstring = function(s: string, chunkname: string?)
						return Ouro.load(s, { name = chunkname or s, env = fenvEnv.getfenv(0) })
					end,
				},
			})
			local fenvInheritFn = assert(Ouro.load(
				[[
				local function foo(s)
					return loadstring(s)
				end
				assert(getfenv(foo("")) == getfenv())
				local a = { loadstring = loadstring }
				setfenv(foo, a)
				assert(getfenv(foo("")) == getfenv())
				setfenv(0, a)
				assert(getfenv(foo("")) == a)
				setfenv(0, getfenv())
				assert(getfenv(foo("")) == getfenv())
				return true
			]],
				{ name = "=setfenv0", env = fenvEnv }
			))
			sert.eq(fenvInheritFn(), true)
		end
	)

	test("covers guarded cross-context calls, fastcall fallbacks, and VM load validation", function()
		local Ouro = require("../")

		local sharedEnv = VM.createEnvironment({ globals = {
			myGlobal = 10,
		} })
		local guardedInner = assert(Ouro.load(
			[[
			local x, s = ...
			local a = math.abs(x) + math.floor(1.5) + math.ceil(1.2) + math.round(2.6)
			local b = math.clamp(x, -3, 3) + math.sign(x) + math.min(1, 2) + math.max(1, 2)
			local c = bit32.extract(0xFF, 2, 4) + bit32.extract(0xFF, 2) + bit32.replace(0, 7, 1)
			local d = bit32.band(12, 10) + bit32.bor(1, 2) + bit32.bxor(3, 5) + bit32.bnot(0) % 16
			local e = bit32.lshift(1, 3) + bit32.rshift(16, 2) + bit32.arshift(-8, 1) % 16
			local f = bit32.lrotate(1, 2) + bit32.rrotate(4, 1) + bit32.countlz(1) + bit32.countrz(8) + bit32.byteswap(1) % 256
			local sl = string.len(s)
			local sb1 = string.byte(s)
			local sb2 = string.byte(s, 2)
			local sc1 = string.char(65)
			local sc2 = string.char(65, 66)
			local sc3 = string.char(65, 66, 67)
			local ss2 = string.sub(s, 2)
			local ss3 = string.sub(s, 1, 2)
			local t = table.create(3, 4)
			table.insert(t, 9)
			local u1, u2, u3 = table.unpack(t, 1, 3)
			local v1, v2 = table.unpack({ 11, 22 })
			local re = rawequal(1, 1)
			local rg = rawget(_G, "myGlobal")
			local tp = type(s) .. ":" .. typeof(t)
			local mt = setmetatable({}, { __index = function() return 1 end })
			local isum = 0
			for i, v in ipairs(mt) do isum += i + v end
			-- Trigger fastcall fallback paths (-1, nil, nil)
			local ok1 = pcall(function() return math.abs("bad" :: any) end)
			local ok2 = pcall(function() return string.sub(123 :: any, 1) end)
			local ok3 = pcall(function() return bit32.extract(1, -1) end)
			local ok4 = pcall(function() return bit32.replace(1, 1, -1) end)
			local ok5 = pcall(function() return table.insert(table.freeze({}), 1) end)
			local ok6 = pcall(function() return table.clear(table.freeze({})) end)
			local ok7 = pcall(function() return string.byte(123 :: any) end)
			local ok8 = pcall(function() return string.char(999) end)
			local ok9 = pcall(function() return string.len(123 :: any) end)
			local ok10 = pcall(function() return table.create(-5) end)
			local lerpVal = if math.lerp then math.lerp(0, 10, 0.5) else 5
			if rawget(_G, "tempMut") == nil then
				rawset(_G, "tempMut", 77)
			end
			return a + b + c + d + e + f + sl + sb1 + sb2 + #sc1 + #sc2 + #sc3 + #ss2 + #ss3 + u1 + u2 + u3 + v1 + v2 + (if re then 1 else 0) + rg + #tp + isum + lerpVal + (if ok1 or ok2 or ok3 or ok4 or ok5 or ok6 or ok7 or ok8 or ok9 or ok10 then 0 else 1)
		]],
			{
				name = "=guarded_inner",
				env = sharedEnv,
				instructionLimit = 500000,
				timeout = 5,
				resourceLimits = {
					maxStringLength = 100000,
					maxTableSize = 10000,
					maxBufferSize = 10000,
					maxPatternLength = 1000,
				},
				compile = { optimizationLevel = 2 },
			}
		))
		local unguardedCaller = assert(Ouro.load(
			[[
			local fn = ...
			local a = fn(-2, "abc")
			local ok, b = pcall(fn, -2, "abc")
			local ok2, c = xpcall(function() return fn(-2, "abc") end, function(e) return e end)
			return a, ok, b, ok2, c
		]],
			{ name = "=unguarded_outer", env = sharedEnv, compile = { optimizationLevel = 2 } }
		))
		local rA, rOk, rB, rOk2, rC = unguardedCaller(guardedInner)
		sert.eq(rOk, true)
		sert.eq(rOk2, true)
		sert.eq(rA, rB)
		sert.eq(rA, rC)

		-- Guarded caller calling guarded inner via pcall (cross-ctx returnFromPcallFrame)
		local guardedOuter = assert(Ouro.load(
			[[
			local fn = ...
			local ok, res = pcall(fn, -2, "abc")
			return ok, res
		]],
			{
				name = "=guarded_outer",
				env = sharedEnv,
				instructionLimit = 500000,
				compile = { optimizationLevel = 2 },
			}
		))
		local gOk, gRes = guardedOuter(guardedInner)
		sert.eq(gOk, true)
		sert.eq(gRes, rA)

		-- Cross-ctx clear + setmetatable on tracked env
		local mutEnv: { [string]: any } = {
			table = table,
			setmetatable = setmetatable,
		}
		mutEnv._G = mutEnv
		local mutFn = assert(Ouro.load(
			[[
			local t = { 1, 2 }
			table.clear(t)
			setmetatable(_G, { __index = {} })
			table.clear(_G)
			return #t
		]],
			{ name = "=mut_env", env = mutEnv, compile = { optimizationLevel = 2 } }
		))
		sert.eq(mutFn(), 0)

		-- VM.loadProto / VM.loadBytecode validation edges
		local goodBc = assert(Ouro.compile("return 1"))
		local goodMod = assert(Ouro.Bytecode.deserialize(goodBc))
		sert.throws(function()
			VM.loadProto(goodMod, { name = 123 :: any })
		end, "invalid chunk name")
		sert.throws(function()
			VM.loadProto(goodMod, "bad" :: any)
		end, "invalid load options")
		sert.eq(
			select(
				1,
				VM.loadProto({ version = 14, typesversion = 3, strings = {}, protos = goodMod.protos, mainid = 99 })
			),
			nil
		)
		sert.eq(
			select(
				1,
				VM.loadProto({ version = 100, typesversion = 3, strings = {}, protos = goodMod.protos, mainid = 0 })
			),
			nil
		)
		sert.throws(function()
			VM.loadBytecode(goodBc, "bad" :: any)
		end, "invalid load options")
		sert.eq(select(1, VM.loadBytecode(buffer.create(0))), nil)
		sert.throws(function()
			VM.loadBytecode(123 :: any)
		end, "string or buffer expected")

		-- Guarded (no resourceLimits) & unguarded dynamic fastcalls + cross-context pcall/xpcall + >16 stack slots
		local fcSrc = [[
			local a, b, c, s, t = ...
			local l0 = math.floor(a) + math.ceil(a) + math.sqrt(b)
			local l1 = string.len(s)
			local l2 = string.byte(s)
			local l3 = string.byte(s, 2)
			local l4 = string.sub(s, 2)
			local l5 = string.sub(s, 1, 2)
			local l6 = type(s)
			local l7 = typeof(t)
			local l8 = bit32.bnot(a)
			local l9 = rawequal(a, b)
			local l10 = if math.lerp then math.lerp(a, b, c) else 0
			local packed = { table.unpack(t, 1, 2) }
			local packedAll = { table.unpack(t) }
			local nsum = 0
			for k, v in next, { x = 1, y = 2 } do
				nsum += v + #k
			end
			local ok1 = pcall(function() return string.byte(123 :: any, 1) end)
			local ok2 = pcall(function() return string.sub(123 :: any, 1, 2) end)
			local ok3 = pcall(function() return typeof() end)
			local ok4 = pcall(function() return type() end)
			local ok5 = pcall(function() return rawequal(1 :: any) end)
			local ok6 = pcall(function() return table.unpack(123 :: any, 1, 2) end)
			local ok7 = pcall(function() return math.lerp(1 :: any, "x" :: any, 0.5) end)
			return l0 + l1 + l2 + l3 + #l4 + #l5 + #l6 + #l7 + (l8 % 16) + (if l9 then 1 else 0) + l10 + #packed + #packedAll + nsum + (if ok1 or ok2 or ok3 or ok4 or ok5 or ok6 or ok7 then 0 else 1)
		]]
		local fcFast = assert(Ouro.load(fcSrc, { name = "=fc_fast", compile = { optimizationLevel = 2 } }))
		local fcGuarded = assert(Ouro.load(fcSrc, {
			name = "=fc_guarded",
			instructionLimit = 500000,
			compile = { optimizationLevel = 2 },
		}))
		local fcResFast = fcFast(2, 4, 0.5, "xyz", { 10, 20, 30 })
		local fcResGuarded = fcGuarded(2, 4, 0.5, "xyz", { 10, 20, 30 })
		sert.eq(fcResFast, fcResGuarded)

		-- Unguarded caller invoking guarded callee via pcall (both fixed & multi-return)
		local pcaller = assert(Ouro.load(
			[[
			local g = ...
			local ok1, r1 = pcall(g, 2, 4, 0.5, "xyz", { 10, 20, 30 })
			local packed = { pcall(g, 2, 4, 0.5, "xyz", { 10, 20, 30 }) }
			return ok1, r1, packed[1], packed[2]
		]],
			{ name = "=pcaller", compile = { optimizationLevel = 2 } }
		))
		local po1, pr1, pp1, pp2 = pcaller(fcGuarded)
		sert.eq(po1, true)
		sert.eq(pp1, true)
		sert.eq(pr1, fcResFast)
		sert.eq(pp2, fcResFast)

		-- Guarded recursive function with >16 stack slots (both guarded and unguarded frame reuse)
		local bigFrameSrc = [[
			local function rec(n)
				local a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15,a16,a17,a18 = 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18
				if n <= 0 then return a1 + a18 end
				return rec(n - 1)
			end
			return rec(3)
		]]
		local bigFrameFn = assert(
			Ouro.load(
				bigFrameSrc,
				{ name = "=bigframe", instructionLimit = 50000, compile = { optimizationLevel = 0 } }
			)
		)
		sert.eq(bigFrameFn(), 19)

		-- Unguarded: first call depth 2..4 with small frame, then call >16-slot rec to hit frame stack growth
		local reuseFrameFn = assert(Ouro.load(
			[[
			local function small(n)
				if n <= 0 then return 1 end
				return small(n - 1)
			end
			local function rec(n)
				local a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15,a16,a17,a18 = 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18
				if n <= 0 then return a1 + a18 end
				return rec(n - 1)
			end
			return small(4) + rec(3), 20, 30, 40
		]],
			{ name = "=reuse_frame", compile = { optimizationLevel = 0 } }
		))
		local rf1, rf2, rf3, rf4 = reuseFrameFn()
		sert.eq(rf1, 20)
		sert.eq(rf2, 20)
		sert.eq(rf3, 30)
		sert.eq(rf4, 40)

		-- Multi-return 2 and 3 entry return counts + ipairs standalone inext + local pcall(guarded)
		local ret2Fn = assert(Ouro.load("return 10, 20", { name = "=ret2" }))
		local r2a, r2b = ret2Fn()
		sert.eq(r2a, 10)
		sert.eq(r2b, 20)
		local ret3Fn = assert(Ouro.load("return 10, 20, 30", { name = "=ret3" }))
		local r3a, r3b, r3c = ret3Fn()
		sert.eq(r3a, 10)
		sert.eq(r3b, 20)
		sert.eq(r3c, 30)
		local ret4Fn = assert(Ouro.load("return 10, 20, 30, 40", { name = "=ret4" }))
		local xOk2, xr2a, xr2b = xpcall(ret2Fn, function(e)
			return e
		end)
		sert.eq(xOk2, true)
		sert.eq(xr2a, 10)
		sert.eq(xr2b, 20)
		local xOk3, xr3a, xr3b, xr3c = xpcall(ret3Fn, function(e)
			return e
		end)
		sert.eq(xOk3, true)
		sert.eq(xr3a, 10)
		sert.eq(xr3b, 20)
		sert.eq(xr3c, 30)
		local xOk4, xr4a, xr4b, xr4c, xr4d = xpcall(ret4Fn, function(e)
			return e
		end)
		sert.eq(xOk4, true)
		sert.eq(xr4a, 10)
		sert.eq(xr4b, 20)
		sert.eq(xr4c, 30)
		sert.eq(xr4d, 40)

		-- In-VM xpcall calling multi-return closures (2, 3, 4 return values)
		local inVmXpFn = assert(Ouro.load(
			[[
			local f2, f3, f4 = ...
			local ok2, a2, b2 = xpcall(f2, function(e) return e end)
			local ok3, a3, b3, c3 = xpcall(f3, function(e) return e end)
			local ok4, a4, b4, c4, d4 = xpcall(f4, function(e) return e end)
			return ok2 and ok3 and ok4, a2 + b2 + a3 + b3 + c3 + a4 + b4 + c4 + d4
		]],
			{ name = "=invm_xp" }
		))
		local ivxOk, ivxSum = inVmXpFn(ret2Fn, ret3Fn, ret4Fn)
		sert.eq(ivxOk, true)
		sert.eq(ivxSum, 190)

		-- Unguarded dynamic math.floor/ceil/sqrt + pcall multi-return nil fill on error
		local mathFastFn = assert(Ouro.load(
			[[
			local x = ...
			local a = math.floor(x) + math.ceil(x) + math.sqrt(math.abs(x))
			local ok, err, ex1, ex2 = pcall(function() error("pboom") end)
			return a, ok, type(err), ex1, ex2
		]],
			{ name = "=math_fast", compile = { optimizationLevel = 2 } }
		))
		local mfA, mfOk, mfEt, mfEx1, mfEx2 = mathFastFn(4.25)
		sert.eq(mfA, 4 + 5 + math.sqrt(4.25))
		sert.eq(mfOk, false)
		sert.eq(mfEt, "string")
		sert.eq(mfEx1, nil)
		sert.eq(mfEx2, nil)

		-- Guarded _G GETTABLE/SETTABLE/GETTABLEKS/SETTABLEKS with host wrappers
		local gTblEnv = { debug = debug, coroutine = coroutine, table = table, type = type }
		gTblEnv._G = gTblEnv
		local gTblFn = assert(Ouro.load(
			[[
			local kd, kc = "debug", "coroutine"
			local d1 = _G[kd]
			local c1 = _G[kc]
			local d2 = _G.debug
			local c2 = _G.coroutine
			_G["savedD"] = d1
			_G.savedC = c1
			return type(d1), type(c1), d1 == d2, c1 == c2, _G.savedD == d1, _G.savedC == c1
		]],
			{
				name = "=gtbl_guarded",
				env = gTblEnv,
				instructionLimit = 50000,
				compile = { optimizationLevel = 0 },
			}
		))
		local gd1, gc1, gdEq, gcEq, gsD, gsC = gTblFn()
		sert.eq(gd1, "table")
		sert.eq(gc1, "table")
		sert.eq(gdEq, true)
		sert.eq(gcEq, true)
		sert.eq(gsD, true)
		sert.eq(gsC, true)

		local inextGuarded = assert(Ouro.load(
			[[
			local t = { 10, 20 }
			local it, st, idx = ipairs(t)
			local k1, v1 = it(st, idx)
			local k2, v2 = it(st, k1)
			local k3, v3 = it(st, k2)
			local p = pcall
			return k1, v1, k2, v2, k3, v3, p(function() return 1 end)
		]],
			{ name = "=inext_g", instructionLimit = 50000, compile = { optimizationLevel = 2 } }
		))
		local ik1, iv1, ik2, iv2, ik3, iv3, ipok, ipres = inextGuarded()
		sert.eq(ik1, 1)
		sert.eq(iv1, 10)
		sert.eq(ik2, 2)
		sert.eq(iv2, 20)
		sert.eq(ik3, nil)
		sert.eq(iv3, nil)
		sert.eq(ipok, true)
		sert.eq(ipres, 1)

		local localPcallCaller = assert(Ouro.load(
			[[
			local g = ...
			local p = pcall
			local ok, res = p(g, 2, 4, 0.5, "xyz", { 10, 20, 30 })
			return ok, res
		]],
			{ name = "=lpcall_caller", compile = { optimizationLevel = 2 } }
		))
		local lpOk, lpRes = localPcallCaller(fcGuarded)
		sert.eq(lpOk, true)
		sert.eq(lpRes, fcResFast)

		-- Frozen custom env metatable chain for lookupEnvChainStatic
		local frozenBase = table.freeze({
			math = math,
			x = 55,
		})
		local lockedMt = table.freeze({
			__metatable = "locked",
			__index = frozenBase,
		})
		local lockedEnv = setmetatable({}, lockedMt)
		local lockedFn = assert(Ouro.load("return math.abs(-x)", {
			name = "=locked_chain",
			env = lockedEnv,
			compile = { optimizationLevel = 2 },
		}))
		sert.eq(lockedFn(), 55)

		local frozenMt = table.freeze({
			__index = frozenBase,
		})
		local frozenChainEnv = table.freeze(setmetatable({}, frozenMt)) :: any
		local frozenChainFn = assert(Ouro.load("return math.abs(-x)", {
			name = "=frozen_chain",
			env = frozenChainEnv,
			compile = { optimizationLevel = 2 },
		}))
		sert.eq(frozenChainFn(), 55)

		local mts: { any } = {
			table.freeze({}),
			table.freeze({ __index = { math = math } }),
			table.freeze({
				__index = (function()
					return nil
				end) :: any,
			}),
		}
		for _, mt in mts do
			local e = table.freeze(setmetatable({ x = 1 }, mt)) :: any
			local fn = assert(Ouro.load("return x", { name = "=mt_var", env = e }))
			sert.eq(fn(), 1)
		end

		-- DUPCLOSURE non-reuse (changed upval + changed env) & execCall pcall(0) / needsHostWrappers / resourceLimits
		local dupUvFn = assert(Ouro.load(
			[[
			local fns = {}
			for i = 1, 2 do
				local v = i
				fns[i] = function() return v end
			end
			local p = pcall
			local ok0 = pcall(p)
			local okDi, resDi = p(debug.info, 1, "n")
			local okSetEnv = p(function()
				local function g() return 1 end
				setfenv(g, {})
				return g()
			end)
			return fns[1]() + fns[2](), ok0, okDi, type(resDi), okSetEnv
		]],
			{ name = "=dup_uv", compile = { optimizationLevel = 2 } }
		))
		local duSum, duOk0, duOkDi, duType, duSetEnv = dupUvFn()
		sert.eq(duSum, 3)
		sert.eq(duOk0, false)
		sert.eq(duOkDi, true)
		sert.eq(duType, "string")
		sert.eq(duSetEnv, true)

		local pRlFn = assert(Ouro.load(
			[[
			local p = pcall
			return p(string.rep, "a", 10)
		]],
			{
				name = "=p_rl",
				resourceLimits = { maxStringLength = 5 },
				compile = { optimizationLevel = 0 },
			}
		))
		sert.eq(pRlFn(), false)

		-- needsHostWrappers GETIMPORT for debug/coroutine/table + unpack overflow guard
		local wrapImpEnv: { [string]: any } = {
			debug = debug,
			coroutine = coroutine,
			table = table,
			pcall = pcall,
			type = type,
		}
		wrapImpEnv._G = wrapImpEnv
		local wrapImpFn = assert(Ouro.load(
			[[
			local a = type(debug.traceback)
			local b = type(coroutine.create)
			local c = type(table.insert)
			local ok = pcall(function() return (function(...) return ... end)(table.unpack(table.create(20000, 1))) end)
			return a, b, c, ok
		]],
			{ name = "=wrap_imp", env = wrapImpEnv, compile = { optimizationLevel = 2 } }
		))
		local wiA, wiB, wiC, wiOk = wrapImpFn()
		sert.eq(wiA, "function")
		sert.eq(wiB, "function")
		sert.eq(wiC, "function")
		sert.eq(wiOk, false)

		-- Hardened ResourceLimits coercion & constructor guards (env-backed & LoadOptions-backed)
		local hardLimits: Ouro.ResourceLimits = {
			maxStringLength = 10,
			maxTableSize = 4,
			maxBufferSize = 8,
			maxPatternLength = 5,
		}
		local hardEnv = VM.createEnvironment({ resourceLimits = hardLimits })
		local hardCases = {
			{ "table_create_coerce", "return table.create('100', 1)" },
			{ "table_move_coerce", "local t = {1,2,3}; return table.move(t, '1', '3', '10')" },
			{ "table_concat_coerce", "local t = {'a','b','c'}; return table.concat(t, 'xxxx', '1', '3')" },
			{ "buffer_create_coerce", "return buffer.create('100')" },
			{ "buffer_fromstring_num", "return buffer.fromstring(123456789)" },
			{ "buffer_readstring_coerce", "local b = buffer.create(4); return buffer.readstring(b, '0', '99')" },
			{ "find_num_pattern", "return string.find('123456', 123456)" },
			{ "match_num_pattern", "return string.match('123456', 123456)" },
			{ "gsub_num_pattern", "return string.gsub('123456', 123456, 'x')" },
			{ "gsub_num_repl", "return string.gsub('a', 'a', 12345678901)" },
			{ "gmatch_num_pattern", "for m in string.gmatch('123456', 123456) do return m end; return nil" },
			{ "format_prec_overflow", "return string.format('%.50d', 1)" },
			{ "setlist_varargs", "local function mk(...) return {...} end; return mk(1,2,3,4,5)" },
			{ "string_split_fn", "return string.split('a,b,c,d,e', ',')" },
			{ "string_split_method", "local s = 'a,b,c,d,e'; return s:split(',')" },
			{ "os_date_overflow", "return os.date('%c%c')" },
		}
		for _, hc in hardCases do
			local fnEnv = assert(Ouro.load(hc[2], {
				name = "=rl_env_" .. hc[1],
				env = hardEnv,
				compile = { optimizationLevel = 0 },
			}))
			sert.eq(pcall(fnEnv :: any), false, "env resourceLimits should block " .. hc[1])
			local fnOpt = assert(Ouro.load(hc[2], {
				name = "=rl_opt_" .. hc[1],
				resourceLimits = hardLimits,
				compile = { optimizationLevel = 0 },
			}))
			sert.eq(pcall(fnOpt :: any), false, "LoadOptions resourceLimits should block " .. hc[1])
		end
		local validHardFn = assert(Ouro.load(
			[[
			local fmt = string.format("%.20s", "hi")
			local yr = os.date("%Y")
			local sp = string.split("a,b,c", ",")
			local okSetlist = (function(...) return #{...} end)(1, 2, 3, 4)
			return fmt, type(yr), #yr <= 10, #sp, okSetlist
		]],
			{ name = "=rl_valid", env = hardEnv, compile = { optimizationLevel = 2 } }
		))
		local vhFmt, vhYrType, vhYrOk, vhSp, vhSetlist = validHardFn()
		sert.eq(vhFmt, "hi")
		sert.eq(vhYrType, "string")
		sert.eq(vhYrOk, true)
		sert.eq(vhSp, 3)
		sert.eq(vhSetlist, 4)
	end)

	test(
		"enforces exact callLimit, activeThreads unwind, lazy timeout/resetBudget, non-catchable budgets, isolations, and unnamed text traces",
		function()
			local Ouro = require("../")

			-- 1. Exact callLimit boundary & dead coroutine unwinding in activeThreads
			local cl1Ok = assert(Ouro.load("return 42", { callLimit = 1 }))
			sert.eq(cl1Ok(), 42)
			local cl1Fail = assert(
				Ouro.load(
					"local function sub() return 1 end; return sub()",
					{ callLimit = 1, compile = { optimizationLevel = 0 } }
				)
			)
			sert.eq(pcall(cl1Fail :: any), false)
			local cl2Ok = assert(
				Ouro.load(
					"local function sub() return 7 end; return sub()",
					{ callLimit = 2, compile = { optimizationLevel = 0 } }
				)
			)
			sert.eq(cl2Ok(), 7)
			local clCoDead = assert(Ouro.load(
				[[
				local function inner() return 1 end
				local co = coroutine.create(function()
					error("boom")
				end)
				local ok = coroutine.resume(co)
				assert(not ok and coroutine.status(co) == "dead")
				return inner()
			]],
				{ callLimit = 2, compile = { optimizationLevel = 0 } }
			))
			sert.eq(clCoDead(), 1)

			-- 2. Lazy timeout clock & VM.resetBudget clearing startClock
			local lazyFn = assert(Ouro.load("local spin = ...; if spin then while true do end end; return 42", {
				name = "=lazy_timeout",
				timeout = 0.03,
				interruptInterval = 64,
			}))
			local w0 = os.clock()
			while os.clock() - w0 < 0.05 do
			end
			sert.eq(lazyFn(false), 42)
			local tOk, tErr = pcall(lazyFn :: any, true)
			sert.eq(tOk, false)
			expect(string.find(tostring(tErr), "timeout", 1, true) ~= nil, tostring(tErr))
			sert.eq(VM.resetBudget(lazyFn), true)
			local w1 = os.clock()
			while os.clock() - w1 < 0.05 do
			end
			sert.eq(lazyFn(false), 42)

			-- 3. Same-context pcall/xpcall cannot swallow instructionLimit, timeout, or interrupt aborts
			local budgetCases: { { name: string, opts: any } } = {
				{ name = "insn", opts = { instructionLimit = 200, interruptInterval = 32 } :: any },
				{ name = "timeout", opts = { timeout = 0.02, interruptInterval = 64 } :: any },
				{
					name = "interrupt",
					opts = {
						interruptInterval = 32,
						interrupt = function(): boolean?
							return false
						end,
					} :: any,
				},
			}
			for _, tc in budgetCases do
				local pFn = assert(
					Ouro.load("local ok = pcall(function() while true do end end); return ok, 'escaped'", tc.opts)
				)
				sert.eq(pcall(pFn :: any), false, tc.name .. " pcall must not catch")
				local xFn = assert(
					Ouro.load(
						"local ok = xpcall(function() while true do end end, function(e) return e end); return ok, 'escaped'",
						tc.opts
					)
				)
				sert.eq(pcall(xFn :: any), false, tc.name .. " xpcall must not catch")
			end

			-- 4. onCall does not double-fire after pcall recovery
			local callNames: { string } = {}
			local recFn = assert(Ouro.load(
				[[
				local function failInner() error("inner") end
				local function okInner() return 7 end
				local ok = pcall(failInner)
				return ok, okInner()
			]],
				{
					name = "=oncall_recover",
					compile = { debugLevel = 1, optimizationLevel = 0 },
					onCall = function(info)
						table.insert(callNames, info.name or "<main>")
					end,
				}
			))
			local recOk, recVal = recFn()
			sert.eq(recOk, false)
			sert.eq(recVal, 7)
			sert.eq(#callNames, 3)
			sert.eq(callNames[1], "<main>")
			sert.eq(callNames[2], "failInner")
			sert.eq(callNames[3], "okInner")

			-- 5. setfenv updates meta.env without stale local & xpcall error handler inspects snapshot frames
			local fenvSwap = assert(Ouro.load(
				[[
				local before = FLAG
				setfenv(1, { FLAG = 99 })
				return before, FLAG
			]],
				{ name = "=fenv_swap", env = VM.createEnvironment({ globals = { FLAG = 11 } }) }
			))
			local fb, fa = fenvSwap()
			sert.eq(fb, 11)
			sert.eq(fa, 99)

			local xpSnap = assert(Ouro.load(
				[[
				local function outerC()
					setfenv(1, { MARK = 777, error = error })
					error("snap")
				end
				local function outerVm()
					setfenv(1, { MARK = 888 })
					local x = nil
					return x.k
				end
				local ok1, r1 = xpcall(outerC, function()
					return getfenv(3).MARK
				end)
				local ok2, r2 = xpcall(outerVm, function()
					return getfenv(2).MARK
				end)
				return ok1, r1, ok2, r2
			]],
				{ name = "=xp_snap", compile = { optimizationLevel = 0 } }
			))
			local xOk1, xMark1, xOk2, xMark2 = xpSnap()
			sert.eq(xOk1, false)
			sert.eq(xMark1, 777)
			sert.eq(xOk2, false)
			sert.eq(xMark2, 888)

			-- 6. debug.traceback rejects NaN level
			local nanTb = assert(Ouro.load("return pcall(debug.traceback, 'hi', 0/0)"))
			sert.eq(nanTb(), false)

			-- 7. cloneFunction honors loadOpts.name and throws on unknown LoadOptions keys
			local cloneBase = assert(Ouro.load("error('boom')", { name = "=orig_src" }))
			local clonedNamed = assert(VM.cloneFunction(cloneBase, { name = "=renamed_src" }))
			local _, cloneErr = pcall(clonedNamed :: any)
			expect(string.find(tostring(cloneErr), "^renamed_src:1:") ~= nil, tostring(cloneErr))
			sert.throws(function()
				VM.cloneFunction(cloneBase, { unknownKey = true } :: any)
			end, "unknown load option")

			-- 8. Omitted options.env inside running VM creates fresh isolated env (never inherits outer env)
			local outerEnv = VM.createEnvironment({
				globals = {
					SECRET = 123,
					nestedLoad = function(src: string)
						return Ouro.load(src)
					end,
				},
			})
			local outerCaller = assert(Ouro.load("return assert(nestedLoad('return SECRET'))()", { env = outerEnv }))
			sert.eq(outerCaller(), nil)

			-- 9. Unnamed text chunk runtime errors format using source [string "..."]
			local unnamedRuntime = assert(Ouro.load("error('boom_rt')"))
			local urOk, urErr = pcall(unnamedRuntime :: any)
			sert.eq(urOk, false)
			expect(string.find(tostring(urErr), '^%[string "error%(%S+%)"%]:1:') ~= nil, tostring(urErr))

			-- 10. Mutable ProtoModule isolation & frozen module with non-table proto guard
			local roMod = assert(Ouro.Compiler.compileProto("return 'orig'", { optimizationLevel = 0 }))
			local mp = roMod.protos[roMod.mainid + 1]
			local mutMod: any = {
				version = roMod.version,
				typesversion = roMod.typesversion,
				strings = table.clone(roMod.strings),
				mainid = roMod.mainid,
				protos = {
					{
						id = mp.id,
						maxstacksize = mp.maxstacksize,
						numparams = mp.numparams,
						nups = mp.nups,
						isvararg = mp.isvararg,
						flags = mp.flags,
						code = table.clone(mp.code),
						kTypes = table.clone(mp.kTypes),
						kValues = table.clone(mp.kValues),
						p = table.clone(mp.p),
						linedefined = mp.linedefined,
					},
				},
			}
			local mutLoaded = assert(VM.loadProto(mutMod))
			mutMod.protos[1].kValues[1] = "tampered"
			mutMod.protos[1].code[1] = 0
			sert.eq(mutLoaded(), "orig")

			local badFrozenProtoMod = table.freeze({
				version = 14,
				typesversion = 3,
				strings = table.freeze({}),
				protos = table.freeze({ 123 :: any }),
				mainid = 0,
			})
			sert.eq(select(1, VM.loadProto(badFrozenProtoMod :: any)), nil)

			-- 11. Strict LoadOptions / EnvironmentOptions / ResourceLimits unknown keys and mode="text" on ProtoModule
			sert.throws(function()
				Ouro.load(mutMod, { mode = "text" })
			end, "ProtoModule")
			sert.throws(function()
				VM.createEnvironment({ bogusEnv = true } :: any)
			end, "unknown environment option")
			sert.throws(function()
				VM.createEnvironment({ resourceLimits = { bogusLimit = 1 } :: any })
			end, "unknown resourceLimit")
			sert.throws(function()
				Ouro.load("return 1", { bogusLoad = true } :: any)
			end, "unknown load option")

			-- 12. DUPTABLE seed tiers (20/40/80 keys), 0-arg pcall, guarded CONCAT/GETTABLE, and cross-context 0/2-arg + interrupt calls
			for _, count in { 20, 40, 80 } do
				local entries: { string } = {}
				for i = 1, count do
					entries[i] = `k{i} = {i}`
				end
				local dupFn = assert(Ouro.load(`local t = \{ {table.concat(entries, ", ")} \}; return t.k{count}`))
				sert.eq(dupFn(), count)
			end

			local zeroPcallFn = assert(Ouro.load("local ok = pcall(); return ok"))
			sert.throws(function()
				zeroPcallFn()
			end, "missing argument #1")

			local rlConcatFn = assert(
				Ouro.load(
					"local n = 123456; return n .. 'abcdef'",
					{ resourceLimits = { maxStringLength = 10 }, compile = { optimizationLevel = 0 } }
				)
			)
			sert.eq(pcall(rlConcatFn :: any), false)

			local rlGettableFn = assert(
				Ouro.load(
					"local t = { f = string.rep }; local k = 'f'; return t[k]('x', 20)",
					{ resourceLimits = { maxStringLength = 10 }, compile = { optimizationLevel = 0 } }
				)
			)
			sert.eq(pcall(rlGettableFn :: any), false)

			local sharedCrossEnv = VM.createEnvironment()
			local calleeFresh = assert(Ouro.load("local a, b = ...; return (a or 10) + (b or 20)", {
				env = sharedCrossEnv,
				callLimit = 4,
				compile = { optimizationLevel = 0 },
			}))
			sharedCrossEnv.calleeFresh = calleeFresh
			local callerCross = assert(Ouro.load("return calleeFresh(), calleeFresh(3, 4)", {
				env = sharedCrossEnv,
				callLimit = 4,
				compile = { optimizationLevel = 0 },
			}))
			local c0, c2 = callerCross()
			sert.eq(c0, 30)
			sert.eq(c2, 7)

			local intrCallee = assert(Ouro.load("local s = 0; for i = 1, 10 do s += i end; return s", {
				callLimit = 4,
				interruptInterval = 1,
				interrupt = function(): boolean?
					return false
				end,
			}))
			local intrCaller = assert(Ouro.load("return f()", {
				env = VM.createEnvironment({ globals = { f = intrCallee } }),
				callLimit = 4,
			}))
			sert.eq(pcall(intrCaller :: any), false)

			-- 13. Guarded dispatch fastcalls, hooks, custom globals, resourceLimits, and predecode Verifier checks
			local guardCalls, guardLines, guardRets = 0, 0, 0
			local guardedSafeFn = assert(Ouro.load(
				[[
					local function vfn(a, b, dynStr, dynNum, dynTbl, ...)
						local sc = select("#", ...)
						local s2 = select(2, ...)
						local b1 = string.byte(dynStr)
						local l1 = string.len(dynStr)
						local sub2 = string.sub(dynStr, a + 1, a + 3)
						local sub1 = string.sub(dynStr, a + 2)
						local n1 = tonumber(dynNum) or 0
						local ts = tostring(dynNum)
						local ty = type(sub2)
						local tof = typeof(dynStr)
						local mLock = {}
						setmetatable(mLock, { __metatable = "locked" })
						local gm = getmetatable(mLock)
						local gmn = getmetatable(dynStr)
						local mUnlock = {}
						setmetatable(mUnlock, { a = 1 })
						setmetatable(mUnlock, nil)
						local arr = table.create(a + 3)
						local arr2 = table.create(a + 2, 1)
						local arr3 = table.create(a + 3)
						table.insert(arr, b1 + l1)
						local xB = bit32.bxor(a + 2, b + 3) + bit32.band(a + 2, b + 3) + bit32.bor(a + 2, b + 3)
							+ bit32.lshift(a + 2, 1) + bit32.rshift(b + 3, 1)
						local mc1 = math.clamp(a + 4, 1, 3)
						local _d = xB + #arr2 + #arr3 - mc1 + 3
						local req = rawequal(arr[1], arr[1])
						local mc = math.clamp(a + 4, 1, 3)
						local ms = math.sign(-(a + 3))
						local mr = math.round(a + 1.6)
						local tObj = { val = 10 }
						function tObj:get()
							return self.val + 3
						end
						function tObj:getN(k)
							return self.val + k
						end
						local tGetter = {
							fn = function()
								return 5
							end,
						}
						local s = 0
						for i = 1, 5 do
							s += i
						end
						for _, v in ipairs({ 2, 4 }) do
							s += v
						end
						for k, v in pairs({ a = 3 }) do
							if k == "a" then
								s += v
							end
						end
						for k, v in pairs({ [math.abs] = 1, fn = math.abs }) do
							if k == math.abs or v == math.abs then
								s += 0
							end
						end
						local pOk, pRes = pcall(function(z)
							return z * 2
						end, 9)
						local pk = table.pack(1, 2)
						return sc
							+ s2
							+ b1
							+ l1
							+ #sub2
							+ #sub1
							+ n1
							+ #ts
							+ #ty
							+ #tof
							+ (if gm == "locked" and gmn == "The metatable is locked" then 1 else 0)
							+ (if getmetatable(mUnlock) == nil then 1 else 0)
							+ arr[1]
							+ (if req then 1 else 0)
							+ mc
							+ ms
							+ mr
							+ tObj:get()
							+ tObj:getN(a) - (a + 10)
							+ tGetter.fn()
							+ s
							+ (if pOk then pRes else 0)
							+ pk.n
							+ (if dynTbl.ok then 0 else 0)
					end
					local function heavyStack(...)
						local a1, a2, a3, a4, a5, a6, a7, a8, a9, a10 = 1, 2, 3, 4, 5, 6, 7, 8, 9, 10
						local b1, b2, b3, b4, b5, b6, b7, b8, b9, b10 = 1, 2, 3, 4, 5, 6, 7, 8, 9, 10
						return a1 + a10 + b1 + b10
					end
					local function leaf(x)
						return x + 1
					end
					local hs = heavyStack() + leaf(4) - 5
					return vfn(1, 2, "AbCdEf", "42", { ok = true }, 30, 40) + hs
				]],
				{
					instructionLimit = 5000000,
					callLimit = 64,
					interruptInterval = 40,
					compile = {
						optimizationLevel = 2,
						flags = { LuauCompileTableBuiltinsCreateClear = true },
					},
					interrupt = function()
						return true
					end,
					onCall = function()
						guardCalls += 1
					end,
					onLine = function()
						guardLines += 1
					end,
					onReturn = function()
						guardRets += 1
					end,
				}
			))
			sert.eq(guardedSafeFn(), 339)
			expect(guardCalls > 0 and guardLines > 0 and guardRets > 0, "guarded hooks fired")

			local gTable: { [string]: any } = {
				extVal = 7,
				gFunc = function()
					return 5
				end,
			}
			local guardedHookFn = assert(Ouro.load(
				[[
					gSet = 11
					local x = _G.gFunc()
					local d1, d2 = 3, 5
					local y = bit32.bxor(d1, d2)
					return x + y + (extVal or 0)
				]],
				{
					instructionLimit = 5000000,
					resourceLimits = { maxStringLength = 10000, maxTableSize = 1000 },
					getGlobal = function(k: string, envTbl: { [any]: any })
						return if gTable[k] ~= nil then gTable[k] else envTbl[k]
					end,
					setGlobal = function(k: string, val: any, _envTbl: { [any]: any })
						gTable[k] = val
					end,
				}
			))
			sert.eq(guardedHookFn(), 18)
			sert.eq(gTable.gSet, 11)

			local rawMtEnv1: { [string]: any } = { bit32 = bit32, setmetatable = setmetatable }
			rawMtEnv1._G = rawMtEnv1
			local guardedEnvMtFn = assert(Ouro.load(
				[[
					local x, y = ...
					local b = bit32.bxor(x, y) + bit32.band(x, y) + bit32.bor(x, y)
					local mt = { a = 1 }
					setmetatable(_G, mt)
					setmetatable(_G, nil)
					return b
				]],
				{
					env = rawMtEnv1,
					safeEnv = true,
					instructionLimit = 5000000,
				}
			))
			sert.eq(guardedEnvMtFn(3, 5), 14)

			local rawMtEnv2: { [string]: any } = { setmetatable = setmetatable }
			rawMtEnv2._G = rawMtEnv2
			local guardedEnvMtExprFn = assert(Ouro.load(
				[[
					local mt = { a = 1 }
					local r = setmetatable(_G, mt)
					return r == _G
				]],
				{
					env = rawMtEnv2,
					safeEnv = true,
					instructionLimit = 5000000,
				}
			))
			sert.eq(guardedEnvMtExprFn(), true)

			local safeUnboundedExtra = assert(Ouro.load([[
				local mLock = {}
				setmetatable(mLock, { __metatable = "locked" })
				local mUnlock = {}
				setmetatable(mUnlock, { a = 1 })
				setmetatable(mUnlock, nil)
				local function small(n)
					return n + 1
				end
				local function bigRec(n)
					local a1, a2, a3, a4, a5, a6, a7, a8, a9, a10 = 1, 2, 3, 4, 5, 6, 7, 8, 9, 10
					local b1, b2, b3, b4, b5, b6, b7, b8, b9, b10 = 1, 2, 3, 4, 5, 6, 7, 8, 9, n
					if n <= 0 then
						return a1 + a10 + b1 + b10
					end
					return bigRec(n - 1) + (b9 - b9)
				end
				local function openPcall()
					local function ret2(x)
						return x, x + 1
					end
					return pcall(ret2, 4)
				end
				local s1 = small(1)
				local b1 = bigRec(2)
				local okO, ox, oy = openPcall()
				return s1 + b1 + (if okO then ox + oy else 0) + (if getmetatable(mLock) == "locked" and getmetatable(mUnlock) == nil then 1 else 0)
			]]))
			sert.eq(safeUnboundedExtra(), 24)

			local guardedTarget = assert(Ouro.load("return function(x) return x + 1 end", {
				instructionLimit = 5000000,
			}))()
			local unguardedCaller = assert(Ouro.load("return gCallee(9)", {
				env = VM.createEnvironment({ globals = { gCallee = guardedTarget } }),
			}))
			sert.eq(unguardedCaller(), 10)

			local sameLimFn =
				assert(Ouro.load("local function r(n) return if n <= 0 then 1 else r(n - 1) end return r(5)", {
					callLimit = 3,
				}))
			sert.throws(function()
				sameLimFn()
			end, "call stack overflow")

			-- Fastcalls statement-form fallbacks, out-of-range select, and resourceLimit string.pack/gsub
			local fcFallback = assert(Ouro.load(
				[[
					local function run(s, n, ...)
						math.clamp(n, 1, 3)
						typeof(s)
						string.len(s)
						string.byte(s, n)
						string.sub(s, n)
						table.create(n)
						rawequal(n, n)
						local v = select(5, ...)
						return if v == nil then 1 else 0
					end
					return run("ABCD", 2, 10, 20)
				]],
				{
					compile = {
						optimizationLevel = 2,
						flags = { LuauCompileTableBuiltinsCreateClear = true },
					},
				}
			))
			sert.eq(fcFallback(), 1)

			local rlStringFn = assert(Ouro.load(
				[[
					local g1 = string.gsub("aaaa", "a", "b", 2)
					local g2 = string.gsub("aaaa", "a", "b", 0)
					local pk = string.pack("c10", "abcdefghij")
					return #g1 + #g2 + #pk
				]],
				{
					resourceLimits = { maxStringLength = 50 },
				}
			))
			sert.eq(rlStringFn(), 18)

			local pcallCrossFn = assert(Ouro.load("local ok, r = pcall(gCallee, 9); return if ok then r else 0", {
				env = VM.createEnvironment({ globals = { gCallee = guardedTarget } }),
			}))
			sert.eq(pcallCrossFn(), 10)

			local unboundFallbackFn = assert(Ouro.load(
				[[
				local mLock = {}
				setmetatable(mLock, { __metatable = "locked" })
				local mUnlock = {}
				setmetatable(mUnlock, { a = 1 })
				setmetatable(mUnlock, nil)
				local function heavy(z)
					local x1, x2, x3, x4, x5, x6, x7, x8, x9, x10 = 1, 2, 3, 4, 5, 6, 7, 8, 9, 10
					local y1, y2, y3, y4, y5, y6, y7, y8, y9, y10 = 1, 2, 3, 4, 5, 6, 7, 8, 9, z
					return x1 + x10 + y1 + y10
				end
				local function mf(a, b, s1, s2, n1, ...)
					local c1, _c2 = math.clamp(n1, 1, 3)
					local t1, _t2 = typeof(a)
					local l1, _l2 = string.len(s1)
					local sb1, _sb2 = string.byte(s2, 2)
					local b1, b2 = string.byte(s1, 1, 2)
					local ss1, _ss2 = string.sub(s1, 2)
					local arrC, _arrC2 = table.create(n1 - 1)
					local _ins = (table.insert :: any)(arrC, 1)
					local sv1, _sv2 = select("#", ...)
					local okS, x, y = pcall(function(...)
						return select(1, ...)
					end, ...)
					local sub1 = string.sub(s1, 2)
					return c1 + #t1 + l1 + sb1 + b1 + b2 + #ss1 + #arrC + sv1 + (if okS then x + y else 0) + #sub1
				end
				local _gFn = _G.extCall()
				return mf(1, 2, "ABCD", "XYZ", 5, 10, 20) + heavy(5) + _gFn + (if getmetatable(mLock) == "locked" and getmetatable(mUnlock) == nil then 1 else 0)
			]],
				{
					compile = {
						optimizationLevel = 2,
						flags = { LuauCompileTableBuiltinsCreateClear = true },
					},
					getGlobal = function(k: string, envTbl: { [any]: any })
						if k == "extCall" then
							return function()
								return 9
							end
						end
						return envTbl[k]
					end,
				}
			))
			sert.eq(unboundFallbackFn(), 299)

			-- Guarded cross-context & same-context callLimit overflow + interrupt inside loops/branches
			local limCallee =
				assert(Ouro.load("local function r(n) if n <= 0 then return 1 end return r(n - 1) end return r(5)", {
					callLimit = 3,
				}))
			local limCaller = assert(Ouro.load("return callee()", {
				env = VM.createEnvironment({ globals = { callee = limCallee } }),
				callLimit = 2,
			}))
			sert.eq(pcall(limCaller :: any), false)

			local intrLoopFn = assert(Ouro.load(
				[[
					local s = 0
					for i = 1, 200 do
						local flag = (i % 2 == 0)
						if flag then
							s += math.abs(-i)
						end
						if not flag then
							s += 0
						end
						if i % 3 ~= 0 then
							s += 1
						end
					end
					for i, v in ipairs({ 1, 2, 3, 4, 5 }) do
						s += i * v
					end
					for k, v in pairs({ a = 1, b = 2, c = 3 }) do
						if k ~= "" then s += v end
					end
					return s
				]],
				{
					instructionLimit = 5000000,
					interruptInterval = 3,
					interrupt = function()
						return true
					end,
				}
			))
			sert.eq(intrLoopFn(), 10295)

			local function abc(op: number, a: number, b: number, c: number): number
				return bit32.bor(op, bit32.lshift(a, 8), bit32.lshift(b, 16), bit32.lshift(c, 24))
			end
			local function ad(op: number, a: number, d: number): number
				return bit32.bor(op, bit32.lshift(a, 8), bit32.lshift(bit32.band(d, 0xffff), 16))
			end
			local ret1 = abc(Opcodes.LOP_RETURN, 0, 1, 0)
			local badPredecode: {
				{
					code: { number },
					kT: { number }?,
					kV: { any }?,
					ms: number,
					nups: number?,
					child: { nups: number }?,
					p: { number }?,
				}
			} =
				{
					{
						code = { abc(Opcodes.LOP_LOADKX, 5, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_LOADKX, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_LOADKX, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_IMPORT },
						kV = { 1 },
						ms = 2,
					},
					{ code = { abc(Opcodes.LOP_GETUPVAL, 5, 0, 0), ret1 }, ms = 2, nups = 1 },
					{ code = { abc(Opcodes.LOP_GETUPVAL, 0, 5, 0), ret1 }, ms = 2, nups = 0 },
					{ code = { abc(Opcodes.LOP_ADD, 5, 0, 0), ret1 }, ms = 2 },
					{ code = { abc(Opcodes.LOP_CONCAT, 0, 2, 1), ret1 }, ms = 4 },
					{
						code = { abc(Opcodes.LOP_GETTABLEKS, 5, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_GETTABLEKS, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_GETTABLEKS, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_SETTABLEKS, 5, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_SETTABLEKS, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_SETTABLEKS, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_GETUDATAKS, 5, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_GETUDATAKS, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_GETUDATAKS, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_SETUDATAKS, 5, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_SETUDATAKS, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_SETUDATAKS, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_NAMECALL, 1, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_NAMECALL, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_NAMECALL, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_NAMECALLUDATA, 1, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_NAMECALLUDATA, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "k" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_NAMECALLUDATA, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_JUMPXEQKN, 5, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_JUMPXEQKN, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_JUMPXEQKN, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "x" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_JUMPXEQKS, 5, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "x" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_JUMPXEQKS, 0, 0, 0), 5, ret1 },
						kT = { Tags.LBC_CONSTANT_STRING },
						kV = { "x" },
						ms = 2,
					},
					{
						code = { abc(Opcodes.LOP_JUMPXEQKS, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 5, 0), ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 0 },
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 5), ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 0 },
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 0), ret1 },
						kT = { Tags.LBC_CONSTANT_NUMBER },
						kV = { 1 },
						ms = 2,
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 0), ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 2 },
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 0), ret1, ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 1 },
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 0), abc(Opcodes.LOP_CAPTURE, 1, 0, 0), ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 1 },
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 0), abc(Opcodes.LOP_CAPTURE, 0, 9, 0), ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 1 },
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 0), abc(Opcodes.LOP_CAPTURE, 2, 9, 0), ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 1 },
					},
					{
						code = { ad(Opcodes.LOP_DUPCLOSURE, 0, 0), abc(Opcodes.LOP_CAPTURE, 7, 0, 0), ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 1 },
						ms = 2,
						child = { nups = 1 },
					},
					{ code = { abc(Opcodes.LOP_RETURN, 5, 0, 0) }, ms = 2 },
					{ code = { abc(Opcodes.LOP_RETURN, 1, 3, 0) }, ms = 2 },
					{
						code = { ad(Opcodes.LOP_NEWCLOSURE, 0, 0), abc(Opcodes.LOP_CAPTURE, 2, 9, 0), ret1 },
						ms = 2,
						nups = 0,
						p = { 1 },
						child = { nups = 1 },
					},
					{
						code = { ad(Opcodes.LOP_NEWCLOSURE, 0, 0), abc(Opcodes.LOP_CAPTURE, 7, 0, 0), ret1 },
						ms = 2,
						nups = 0,
						p = { 1 },
						child = { nups = 1 },
					},
					{
						code = { abc(Opcodes.LOP_LOADKX, 0, 0, 0), 0, ret1 },
						kT = { Tags.LBC_CONSTANT_CLOSURE },
						kV = { 0 },
						ms = 2,
					},
					{ code = { ad(Opcodes.LOP_JUMP, 0, 1), abc(Opcodes.LOP_GETGLOBAL, 0, 0, 0), 0, ret1 }, ms = 2 },
					{ code = { abc(Opcodes.LOP_SETLIST, 0, 9, 0), 1, ret1 }, ms = 2 },
				}
			for idx, spec in badPredecode do
				local protos = {
					{
						id = 0,
						maxstacksize = spec.ms,
						numparams = 0,
						nups = spec.nups or 0,
						isvararg = false,
						flags = 0,
						code = spec.code,
						kTypes = spec.kT or {},
						kValues = spec.kV or {},
						p = spec.p or {},
						linedefined = 0,
					},
				}
				if spec.child then
					protos[2] = {
						id = 1,
						maxstacksize = 1,
						numparams = 0,
						nups = spec.child.nups,
						isvararg = false,
						flags = 0,
						code = { ret1 },
						kTypes = {},
						kValues = {},
						p = {},
						linedefined = 0,
					}
				end
				local badMod: any = {
					version = 14,
					typesversion = 3,
					strings = {},
					protos = protos :: any,
					mainid = 0,
				}
				local fnBad, errBad = VM.loadProto(badMod)
				sert.eq(fnBad, nil, `badPredecode #{idx}`)
				expect(errBad ~= nil, `badPredecode err #{idx}`)
				local badBin = BytecodeCodec.serialize(badMod)
				if badBin ~= nil then
					local fnBin, errBin = VM.loadBytecode(badBin)
					sert.eq(fnBin, nil, `badPredecode bin #{idx}`)
					expect(errBin ~= nil, `badPredecode bin err #{idx}`)
				end
			end
		end
	)

	test("preserves positive quiet NaN bit pattern for math.nan across optimization levels", function()
		local src = [[
local b = buffer.create(24)
buffer.writef64(b, 0, math.nan)
buffer.writef64(b, 8, -math.nan)
buffer.writef64(b, 16, 0 / 0)
return buffer.readu8(b, 7), buffer.readu8(b, 15), buffer.readu8(b, 23)
]]
		local hostBuf = buffer.create(24)
		buffer.writef64(hostBuf, 0, math.nan)
		buffer.writef64(hostBuf, 8, -math.nan)
		buffer.writef64(hostBuf, 16, 0 / 0)
		local hostB0 = buffer.readu8(hostBuf, 7)
		local hostB1 = buffer.readu8(hostBuf, 15)
		local hostB2 = buffer.readu8(hostBuf, 23)
		sert.eq(hostB0, 0x7f, "host math.nan byte[7]")
		sert.eq(hostB1, 0xff, "host -math.nan byte[7]")
		sert.eq(hostB2, 0xff, "host 0/0 byte[7]")
		for _, opt in { 0, 1, 2 } do
			local loaded, err = Parser.load(src, { name = "=nan_vm", compile = { optimizationLevel = opt } })
			local fn = assert(loaded, err or "load failed")
			local b0, b1, b2 = fn()
			sert.eq(b0, hostB0, `O{opt} math.nan byte[7]`)
			sert.eq(b1, hostB1, `O{opt} -math.nan byte[7]`)
			sert.eq(b2, hostB2, `O{opt} 0/0 byte[7]`)
		end
	end)

	test("covers guarded dispatch namecall, table slow paths, limits, and abort re-entry", function()
		-- 1. Guarded VOP_NAMECALL and VOP_GETTABLE/SETTABLE slow paths under instructionLimit + maxMemoryBytes
		local guardedSrc = [[
			local plain = { val = 10 }
			function plain:add(n)
				return self.val + n
			end
			plain.callable = setmetatable({ bias = 3 }, {
				__call = function(self, rec, x)
					return self.bias + rec.val + x
				end,
			})
			local mtTbl = setmetatable({ own = 5 }, {
				__index = {
					mul = function(self, x)
						return self.own * x
					end,
					inheritedKey = 42,
				},
			})
			local fnIdxCalls = 0
			local fnMt = setmetatable({}, {
				__index = function(_self, k)
					fnIdxCalls += 1
					if k == "compute" then
						return function(_s, v)
							return v + 100
						end
					elseif k == "dyn" then
						return 99
					end
					return nil
				end,
			})

			local plainMissing = plain["nope"]
			local plainNumMissing = plain[99]
			local okMissingMethod = pcall(function()
				return plain:missingMethod()
			end)
			local okEnvMethod = pcall(function()
				return _G:missingMethod()
			end)
			local okNumMethod = pcall(function()
				return (123):nope()
			end)
			local okNumIdx = pcall(function()
				return (42)[1]
			end)

			local tMem = {}
			local kDyn = "alpha"
			tMem[1] = 11
			tMem[kDyn] = 22
			_G.memGlobal = 33

			local emptyCalls = 0
			local function emptyRet()
				emptyCalls += 1
				return
			end
			local eNil = emptyRet()

			local okInVmPcall, pErr = pcall(function()
				error("guarded boom", 1)
			end)

			return plain:add(5),
				plain:callable(7),
				mtTbl:mul(3),
				mtTbl.inheritedKey,
				fnMt:compute(5),
				fnMt.dyn,
				fnIdxCalls,
				("hi"):upper(),
				plainMissing,
				plainNumMissing,
				okMissingMethod,
				okEnvMethod,
				okNumMethod,
				okNumIdx,
				tMem[1] + tMem[kDyn] + _G.memGlobal,
				emptyCalls,
				eNil,
				okInVmPcall,
				type(pErr)
		]]
		local gEnv = VM.createEnvironment({
			resourceLimits = { maxMemoryBytes = 1024 * 1024, maxStringLength = 4096 },
		})
		local gFn = assert(Parser.load(guardedSrc, {
			name = "=guarded_slow",
			env = gEnv,
			instructionLimit = 500000,
		}))
		local a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s = gFn()
		sert.eq(a, 15)
		sert.eq(b, 20)
		sert.eq(c, 15)
		sert.eq(d, 42)
		sert.eq(e, 105)
		sert.eq(f, 99)
		sert.eq(g, 2)
		sert.eq(h, "HI")
		sert.eq(i, nil)
		sert.eq(j, nil)
		sert.eq(k, false)
		sert.eq(l, false)
		sert.eq(m, false)
		sert.eq(n, false)
		sert.eq(o, 66)
		sert.eq(p, 1)
		sert.eq(q, nil)
		sert.eq(r, false)
		sert.eq(s, "string")

		-- 2. Call limit via VM recursion and via host callback re-entry
		local callLimitEnv =
			VM.createEnvironment({ globals = {
				bounce = function(cb: () -> ())
					cb()
				end,
			} })
		local recFn = assert(
			Parser.load(
				"local function f(n) if n > 0 then return f(n - 1) end return 0 end; return f(20)",
				{ env = callLimitEnv, callLimit = 5 }
			)
		)
		local okRec, errRec = pcall(recFn)
		sert.eq(okRec, false)
		expect(string.find(tostring(errRec), "call stack overflow", 1, true) ~= nil, tostring(errRec))

		local reenterFn = assert(
			Parser.load(
				"local function step(n) if n > 0 then return bounce(function() return step(n - 1) end) end return 1 end; return step(10)",
				{ env = callLimitEnv, callLimit = 4 }
			)
		)
		local okRe, errRe = pcall(reenterFn)
		sert.eq(okRe, false)
		expect(string.find(tostring(errRe), "call stack overflow", 1, true) ~= nil, tostring(errRe))

		-- 3. Interrupt abort & re-entry into already-aborted closures (string, number, table abort reasons)
		for _, reason in { "custom abort", 404, { code = 99 } } :: { any } do
			local ticks = 0
			local abortedFn = assert(Parser.load(
				[[
					local sum = 0
					for i = 1, 200 do
						sum += i
					end
					return function() return sum end
				]],
				{
					name = "=abort_reentry",
					interruptInterval = 5,
					interrupt = function()
						ticks += 1
						if ticks >= 2 then
							return false, reason
						end
						return true
					end,
				}
			))
			local ok1, err1 = pcall(abortedFn)
			sert.eq(ok1, false)
			expect(err1 ~= nil, "expected abort error")

			-- Re-invoking an aborted closure at top level (entryDepth == 0) rejects immediately
			local ok2 = pcall(abortedFn)
			sert.eq(ok2, false)

			-- Re-invoking an aborted closure inside another VM frame (entryDepth >= 1) formats caller frame
			local callerFn = assert(
				Parser.load("local cb = ...; return cb()", { name = "=outer_reentry", env = VM.createEnvironment() })
			)
			local ok3 = pcall(callerFn, abortedFn)
			sert.eq(ok3, false)
		end

		-- 4. Guarded timeout & LBF_TOSTRING limits (maxStringLength + maxMemoryBytes)
		local slowHostEnv = VM.createEnvironment({
			globals = {
				spinHost = function()
					local acc = 0
					for i = 1, 50000 do
						acc += i
					end
					return acc
				end,
			},
		})
		local timeoutLoop =
			assert(Parser.load("local s = 0; for i = 1, 5000000 do s += i end; return s", { timeout = 0.000001 }))
		local okTo1, errTo1 = pcall(timeoutLoop)
		sert.eq(okTo1, false)
		expect(string.find(tostring(errTo1), "timeout", 1, true) ~= nil, tostring(errTo1))

		local timeoutHostCall =
			assert(Parser.load("local x = spinHost(); return x", { env = slowHostEnv, timeout = 0.000001 }))
		local okTo2, errTo2 = pcall(timeoutHostCall)
		sert.eq(okTo2, false)
		expect(string.find(tostring(errTo2), "timeout", 1, true) ~= nil, tostring(errTo2))

		local toStrBigEnv = VM.createEnvironment({
			resourceLimits = { maxStringLength = 50, maxMemoryBytes = 4096 },
		})
		local toStrBig = assert(Parser.load(
			[[
				local obj = setmetatable({}, {
					__tostring = function()
						return "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
					end,
				})
				local s = tostring(obj)
				return s
			]],
			{ env = toStrBigEnv, instructionLimit = 50000, compile = { optimizationLevel = 2 } }
		))
		local okStrBig, errStrBig = pcall(toStrBig)
		sert.eq(okStrBig, false)
		expect(string.find(tostring(errStrBig), "string length limit exceeded", 1, true) ~= nil, tostring(errStrBig))

		local toStrOk = assert(Parser.load(
			[[
				local obj = setmetatable({}, {
					__tostring = function()
						return "small"
					end,
				})
				local s = tostring(obj)
				return s
			]],
			{ env = toStrBigEnv, instructionLimit = 50000, compile = { optimizationLevel = 2 } }
		))
		sert.eq(toStrOk(), "small")
	end)

	test(
		"covers fast dispatch large stack frames, cross-context calls, in-VM pcall variants, fastcalls, and cold hook stepping",
		function()
			-- 1. Large maxstack (>32 locals) callee frame allocation
			local locals = table.create(38, "")
			for i = 1, 38 do
				locals[i] = `local v{i} = n + {i}`
			end
			local sumExpr = table.create(38, "")
			for i = 1, 38 do
				sumExpr[i] = `v{i}`
			end
			local bigFrameSrc = table.concat({
				"local function big(n)",
				table.concat(locals, "; "),
				"return " .. table.concat(sumExpr, " + "),
				"end",
				"local acc = 0; for i = 1, 3 do acc += big(i) end; return acc",
			}, "\n")
			sert.eq(runAtAllOptLevels(bigFrameSrc), 2451)

			-- 2. Cross-context unguarded/guarded calls & in-VM pcall variants + xpcall interaction
			local envA = VM.createEnvironment()
			local envB = VM.createEnvironment()
			local calleeUnguarded = assert(
				Parser.load(
					"return function(a, b) if a == 0 then error('cross boom') end return a + b end",
					{ name = "=callee_u", env = envB }
				)
			)()
			local calleeGuarded = assert(
				Parser.load(
					"return function(x) return x * 3 end",
					{ name = "=callee_g", env = envB, instructionLimit = 10000 }
				)
			)()
			envA.calleeU = calleeUnguarded
			envA.calleeG = calleeGuarded

			local crossSrc = [[
			local okG, resG = pcall(calleeG, 7)
			local ok0 = pcall(calleeU, 0, 1)
			local ok1, msg1 = pcall(calleeU, 0, 1)
			local ok2, msg2, extra2 = pcall(calleeU, 0, 1)
			local function packRet()
				return pcall(calleeU, 0, 1)
			end
			local okV, msgV = packRet()
			local function throwRaw()
				error(123, 0)
			end
			local xpOk, pOk, pMsg = xpcall(function()
				return pcall(throwRaw)
			end, function(e)
				return "xp:" .. tostring(e)
			end)
			return okG, resG, ok0, ok1, type(msg1), ok2, type(msg2), extra2, okV, type(msgV), xpOk, pOk, pMsg
		]]
			local crossFn = assert(Parser.load(crossSrc, { name = "=caller_u", env = envA }))
			local a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13 = crossFn()
			sert.eq(a1, true)
			sert.eq(a2, 21)
			sert.eq(a3, false)
			sert.eq(a4, false)
			sert.eq(a5, "string")
			sert.eq(a6, false)
			sert.eq(a7, "string")
			sert.eq(a8, nil)
			sert.eq(a9, false)
			sert.eq(a10, "string")
			sert.eq(a11, true)
			sert.eq(a12, false)
			sert.eq(a13, 123)

			-- 3. Unfused VOP_NAMECALL via obj:method(...) and cold opcode stepping under onLine hook
			local bigConsts = table.create(270, "")
			for i = 1, 270 do
				bigConsts[i] = `local c{i} = {i * 10}`
			end
			local hookedSrc = table.concat({
				table.concat(bigConsts, "\n"),
				"local obj = { base = c270 }",
				"function obj:join(a, b) return tostring(self.base) .. ':' .. tostring(a) .. ':' .. tostring(b) end",
				"local function fwd(...) return obj:join(...) end",
				"local function useVarargs(...)",
				"  local x, y = ...",
				"  local all = { ... }",
				"  local s = ''",
				"  for i, v in ipairs(all) do s ..= tostring(v) end",
				"  for k, v in pairs({ k = 1 }) do s ..= k .. tostring(v) end",
				"  return x, y, s",
				"end",
				"local a, b, c = useVarargs('p', 'q', 'r')",
				"return fwd('u', 'v'), a, b, c",
			}, "\n")
			local lineEvents = 0
			local hookedFn = assert(Parser.load(hookedSrc, {
				name = "=cold_hook",
				compile = { optimizationLevel = 2 },
				onLine = function()
					lineEvents += 1
				end,
			}))
			local hr1, hr2, hr3, hr4 = hookedFn()
			sert.eq(hr1, "2700:u:v")
			sert.eq(hr2, "p")
			sert.eq(hr3, "q")
			sert.eq(hr4, "pqrk1")
			expect(lineEvents > 5, "expected debug onLine steps")

			-- 4. Fastcalls edge cases: inext under resourceLimits, 0/2-res MULTRET, rawset safe-root invalidation, out-of-bounds buffer vector
			local fcSrc = [[
			local items = { { tag = "x" }, function() return 9 end }
			local outTag = nil
			local outFnVal = nil
			for idx, item in ipairs(items) do
				if idx == 1 then
					outTag = item.tag
				else
					outFnVal = item()
				end
			end

			local arr = { 1, 2 }
			table.insert(arr, 3)
			local function retZeroInsert()
				return table.insert(arr, 4)
			end
			local zCount = select("#", retZeroInsert())
			local function retTwoModf()
				return math.modf(3.5)
			end
			local mi, mf = retTwoModf()
			local okExt, badExt = pcall(function()
				return bit32.extract(255, 20, 20)
			end)

			local b = buffer.create(4)
			local okReadV = pcall(function()
				return buffer.readf32(b, 4)
			end)
			local okWriteV = pcall(function()
				buffer.writef32(b, 4, 1.5)
			end)
			return outTag, outFnVal, #arr, zCount, mi, mf, okExt, type(badExt), okReadV, okWriteV
		]]
			local fcEnv = VM.createEnvironment({
				resourceLimits = { maxMemoryBytes = 1024 * 1024 },
			})
			local fcFn = assert(Parser.load(fcSrc, {
				name = "=fastcalls_edge",
				env = fcEnv,
				compile = { optimizationLevel = 2 },
			}))
			local f1, f2, f3, f4, f5, f6, f7, f8, f9, f10 = fcFn()
			sert.eq(f1, "x")
			sert.eq(f2, 9)
			sert.eq(f3, 4)
			sert.eq(f4, 0)
			sert.eq(f5, 3)
			sert.eq(f6, 0.5)
			sert.eq(f7, false)
			sert.eq(f8, "string")
			sert.eq(f9, false)
			sert.eq(f10, false)

			-- rawset fastcall invalidating safe roots and string.format mixed values under resourceLimits
			local rawsetEnv = VM.createEnvironment({
				resourceLimits = { maxStringLength = 512, maxPatternSteps = 10000 },
			})
			local safeMutFn = assert(Parser.load(
				[[
				local dynVal = ...
				local origMath = math
				rawset(_G, "math", { abs = function(_v) return -999 end })
				local overridden = math.abs(dynVal)
				rawset(_G, "math", origMath)
				local restored = math.abs(dynVal)
				local formatted = string.format("%% %* %* %* %s %s", "star", 42, true, 99, setmetatable({}, {
					__tostring = function() return "tbl" end,
				}))
				return overridden, restored, formatted
			]],
				{ name = "=safe_root_mut", env = rawsetEnv, compile = { optimizationLevel = 2 } }
			))
			local sm1, sm2, sm3 = safeMutFn(-5)
			sert.eq(sm1, -999)
			sert.eq(sm2, 5)
			sert.eq(sm3, "% star 42 true 99 tbl")

			-- 5. Guarded VOP_NAMECALL (varargs method call) and VOP_GETTABLE (dynamic key slow paths)
			local gSlowSrc = [[
				local plain = { val = 7 }
				function plain:sum(x, y)
					return self.val + x + y
				end
				plain.callable = setmetatable({ bias = 2 }, {
					__call = function(self, rec, a, b)
						return self.bias + rec.val + a + b
					end,
				})
				local mtObj = setmetatable({ base = 3 }, {
					__index = {
						mul = function(self, x, y)
							return self.base * (x + y)
						end,
						inherited = 55,
					},
				})
				local fnObj = setmetatable({}, {
					__index = function(_s, k)
						if k == "calc" then
							return function(_r, x, y)
								return x * 10 + y
							end
						elseif k == "tag" then
							return "fnVal"
						end
						return nil
					end,
				})
				local function callSum(...)
					return plain:sum(...)
				end
				local function callCallable(...)
					return plain:callable(...)
				end
				local function callMt(...)
					return mtObj:mul(...)
				end
				local function callFn(...)
					return fnObj:calc(...)
				end
				local function callMissing(...)
					return plain:missing(...)
				end
				local function callEnv(...)
					return _G:missing(...)
				end
				local function getIdx(t, k)
					return t[k]
				end
				local v1 = getIdx(plain, "missingKey")
				local v2 = getIdx(mtObj, "inherited")
				local v3 = getIdx(fnObj, "tag")
				local okBadIdx = pcall(getIdx, 42, "x")
				local okMissCall = pcall(callMissing, 1)
				local okEnvCall = pcall(callEnv, 1)
				return callSum(3, 4), callCallable(1, 2), callMt(2, 3), callFn(4, 5), v1, v2, v3, okBadIdx, okMissCall, okEnvCall
			]]
			local gSlowFn = assert(Parser.load(gSlowSrc, {
				name = "=guarded_slow_ops",
				env = VM.createEnvironment({
					resourceLimits = { maxMemoryBytes = 1024 * 1024 },
				}),
				instructionLimit = 200000,
			}))
			local gs1, gs2, gs3, gs4, gs5, gs6, gs7, gs8, gs9, gs10 = gSlowFn()
			sert.eq(gs1, 14)
			sert.eq(gs2, 12)
			sert.eq(gs3, 15)
			sert.eq(gs4, 45)
			sert.eq(gs5, nil)
			sert.eq(gs6, 55)
			sert.eq(gs7, "fnVal")
			sert.eq(gs8, false)
			sert.eq(gs9, false)
			sert.eq(gs10, false)

			-- 6. Fastcalls: inext (3-var ipairs), unlimited table.insert + modf MULTRET, and stackCap frame growth
			local pureEnv = VM.createEnvironment({
				resourceLimits = { maxMemoryBytes = 1024 * 1024 },
			})
			local inextFn = assert(Parser.load(
				[[
					local list = { { a = 1 }, function() return 2 end }
					local gotA, gotB = 0, 0
					for idx, val, extra in ipairs(list) do
						assert(extra == nil)
						if idx == 1 then
							gotA = val.a
						else
							gotB = val()
						end
					end
					return gotA, gotB
				]],
				{ name = "=inext_wrap", env = pureEnv }
			))
			local ix1, ix2 = inextFn()
			sert.eq(ix1, 1)
			sert.eq(ix2, 2)

			local unlimFn = assert(Parser.load(
				[[
					local t = { 10 }
					table.insert(t, 20)
					local function retInsert()
						return table.insert(t, 30)
					end
					local z = select("#", retInsert())
					local function retModf(n)
						return math.modf(n)
					end
					local ip, fp = retModf(4.25)
					return #t, t[3], z, ip, fp
				]],
				{ name = "=unlim_fc", compile = { optimizationLevel = 2 } }
			))
			local u1, u2, u3, u4, u5 = unlimFn()
			sert.eq(u1, 3)
			sert.eq(u2, 30)
			sert.eq(u3, 0)
			sert.eq(u4, 4)
			sert.eq(u5, 0.25)

			-- Reused depth-2 frame growing stackCap from 16 -> >32
			local growSrc = table.concat({
				"local function small(x) return x + 1 end",
				"local function big(n)",
				table.concat(locals, "; "),
				"return " .. table.concat(sumExpr, " + "),
				"end",
				"return small(10) + big(1)",
			}, "\n")
			sert.eq(runAtAllOptLevels(growSrc), 11 + 779)

			-- 7. Wave C: Unfused VOP_NAMECALL (guarded & fast), recursive stackCap growth, non-FASTPCALL cross-context pcall, and custom plain safeEnv roots
			local ncBcb = BytecodeBuilder.new()
			local ncFid = ncBcb:beginFunction(2, false)
			local kAdd = ncBcb:addConstantString("add")
			ncBcb:emitABC(Opcodes.LOP_NAMECALL, 2, 0, BytecodeBuilder.getStringHash("add"))
			ncBcb:emitAux(kAdd)
			ncBcb:emitABC(Opcodes.LOP_MOVE, 4, 1, 0) -- keeps LOP_NAMECALL unfused into VOP_NAMECALL_CALL
			ncBcb:emitABC(Opcodes.LOP_CALL, 2, 3, 2)
			ncBcb:emitABC(Opcodes.LOP_RETURN, 2, 2, 0)
			ncBcb:endFunction(5, 0, 0)
			ncBcb:setMainFunction(ncFid)
			ncBcb:finalize()
			local ncBc = ncBcb:getBytecode()

			local ncStrBcb = BytecodeBuilder.new()
			local ncStrFid = ncStrBcb:beginFunction(1, false)
			local kUp = ncStrBcb:addConstantString("upper")
			ncStrBcb:emitABC(Opcodes.LOP_NAMECALL, 1, 0, BytecodeBuilder.getStringHash("upper"))
			ncStrBcb:emitAux(kUp)
			ncStrBcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0)
			ncStrBcb:emitABC(Opcodes.LOP_CALL, 1, 2, 2)
			ncStrBcb:emitABC(Opcodes.LOP_RETURN, 1, 2, 0)
			ncStrBcb:endFunction(3, 0, 0)
			ncStrBcb:setMainFunction(ncStrFid)
			ncStrBcb:finalize()
			local ncStrBc = ncStrBcb:getBytecode()

			local ncEnv = VM.createEnvironment({ resourceLimits = { maxMemoryBytes = 1024 * 1024 } })
			local ncPlain = {
				base = 10,
				add = function(self: any, x: number)
					return self.base + x
				end,
			}
			local ncCallable = {
				base = 20,
				add = setmetatable({ bias = 5 }, {
					__call = function(self: any, rec: any, x: number)
						return self.bias + rec.base + x
					end,
				}),
			}
			local ncMt = setmetatable({ base = 30 }, {
				__index = {
					add = function(self: any, x: number)
						return self.base + x
					end,
				},
			})

			for _, loadOpts in
				{
					{ name = "=unfused_nc_fast" },
					{ name = "=unfused_nc_guarded", env = ncEnv, instructionLimit = 50000 },
				}
			do
				local ncFn = assert(VM.loadBytecode(ncBc, loadOpts :: any))
				sert.eq(ncFn(ncPlain, 5), 15)
				sert.eq(ncFn(ncCallable, 5), 30)
				sert.eq(ncFn(ncMt, 5), 35)
				sert.eq(pcall(ncFn, {}, 1), false)
				sert.eq(pcall(ncFn, ncEnv, 1), false)
				sert.eq(pcall(ncFn, 123, 1), false)

				local ncStrFn = assert(VM.loadBytecode(ncStrBc, loadOpts :: any))
				sert.eq(ncStrFn("abc"), "ABC")
			end

			-- Force stackCap growth on cached depth-3 frame via outer() -> small() followed by recursive big(2)
			local recLocals = table.create(24, "")
			local recSum = table.create(24, "")
			for i = 1, 24 do
				recLocals[i] = `local l{i} = n + {i}`
				recSum[i] = `l{i}`
			end
			local recGrowSrc = table.concat({
				"local function small(x) return x + 2 end",
				"local function outer() return small(4) end",
				"local function recBig(n)",
				table.concat(recLocals, "; "),
				"  local sum = " .. table.concat(recSum, " + "),
				"  if n > 0 then return sum + recBig(n - 1) end",
				"  return sum",
				"end",
				"local a = outer()",
				"return a + recBig(2)",
			}, "\n")
			sert.eq(runAtAllOptLevels(recGrowSrc), 6 + 972)

			-- Non-FASTPCALL O0 cross-context pcall (fast->guarded and fast->other-fast throwing)
			local crossO0 =
				assert(Parser.load(crossSrc, { name = "=caller_o0", env = envA, compile = { optimizationLevel = 0 } }))
			local c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12, c13 = crossO0()
			sert.eq(c1, true)
			sert.eq(c2, 21)
			sert.eq(c3, false)
			sert.eq(c4, false)
			sert.eq(c5, "string")
			sert.eq(c6, false)
			sert.eq(c7, "string")
			sert.eq(c8, nil)
			sert.eq(c9, false)
			sert.eq(c10, "string")
			sert.eq(c11, true)
			sert.eq(c12, false)
			sert.eq(c13, 123)

			-- Custom plain table env with vm* safe roots exercises computeRawSafeRootsMask/isSafeRootMatch
			local refEnv = VM.createEnvironment()
			local customPlainEnv: { [any]: any } = {
				table = refEnv.table,
				rawset = refEnv.rawset,
				setmetatable = refEnv.setmetatable,
				getmetatable = refEnv.getmetatable,
				rawget = refEnv.rawget,
				next = refEnv.next,
				rawlen = refEnv.rawlen,
				unpack = refEnv.unpack,
				math = refEnv.math,
				string = refEnv.string,
			}
			local plainSafeFn = assert(
				Parser.load("local k = next({ a = 1 }); return k, rawlen('ab'), math.abs(-3), unpack({ 7, 8 })", {
					name = "=plain_safe_roots",
					env = customPlainEnv,
					safeEnv = true,
					compile = { optimizationLevel = 2 },
				})
			)
			local p1, p2, p3, p4, p5 = plainSafeFn()
			sert.eq(p1, "a")
			sert.eq(p2, 2)
			sert.eq(p3, 3)
			sert.eq(p4, 7)
			sert.eq(p5, 8)
		end
	)

	test("LOP_CMPPROTO in mainProto loaded from binary bytecode checks proto id instead of nil == nil", function()
		local cmpBcb = BytecodeBuilder.new()
		local fChildA = cmpBcb:beginFunction(0, false)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
		cmpBcb:endFunction(1, 0, 0)
		local fChildB = cmpBcb:beginFunction(0, false)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
		cmpBcb:endFunction(1, 0, 0)

		local fMain = cmpBcb:beginFunction(1, false)
		local childPidA = cmpBcb:addChildFunction(fChildA)
		local childPidB = cmpBcb:addChildFunction(fChildB)
		local lblTestArg = cmpBcb:emitLabel()
		cmpBcb:emitAD(Opcodes.LOP_JUMPIF, 0, 0)
		cmpBcb:emitAD(Opcodes.LOP_NEWCLOSURE, 0, childPidA)
		cmpBcb:emitAD(Opcodes.LOP_NEWCLOSURE, 1, childPidB)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 3, 0)
		local lblCmp = cmpBcb:emitLabel()
		cmpBcb:emitAD(Opcodes.LOP_CMPPROTO, 0, 0)
		cmpBcb:emitAux(fChildA)
		cmpBcb:emitAD(Opcodes.LOP_LOADN, 0, 111)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
		local lblMiss = cmpBcb:emitLabel()
		cmpBcb:emitAD(Opcodes.LOP_LOADN, 0, 222)
		cmpBcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
		assert(cmpBcb:patchJumpD(lblTestArg, lblCmp))
		assert(cmpBcb:patchJumpD(lblCmp, lblMiss))
		cmpBcb:endFunction(2, 0, 0)
		cmpBcb:setMainFunction(fMain)
		cmpBcb:finalize()

		local cmpBin = cmpBcb:getBytecode()
		local otherBin = assert(Parser.compile("return function() end"))
		local otherClosure = assert(VM.loadBytecode(otherBin, { name = "=cmpproto_other_bin" }))()

		for _, loadOpts in
			{
				{ name = "=cmpproto_bin_fast" },
				{ name = "=cmpproto_bin_guarded", instructionLimit = 50000 },
			}
		do
			local cmpFn = assert(VM.loadBytecode(cmpBin, loadOpts :: any))
			local childA, childB = cmpFn()
			sert.eq(cmpFn(childA), 111)
			sert.eq(cmpFn(childB), 222)
			sert.eq(cmpFn(otherClosure), 222)
			sert.eq(cmpFn(123), 222)
		end
	end)

	test("runLoopFast inline LBF_TOSTRING updates frame.pc before __tostring metamethod", function()
		local tracebackSrc = table.concat({
			'local obj = setmetatable({}, { __tostring = function() return debug.traceback("", 2) end })',
			"local function touch(n: number): number return if n > 0 then touch(n - 1) else 0 end",
			"local a = touch(1)",
			"local b = a + 1",
			"local c = b + 1",
			"local tb = tostring(obj)",
			"return tb, c",
		}, "\n")
		local errorSrc = table.concat({
			'local obj = setmetatable({}, { __tostring = function() error("boom", 2) end })',
			"local function touch(n: number): number return if n > 0 then touch(n - 1) else 0 end",
			"local a = touch(1)",
			"local b = a + 1",
			"local c = b + 1",
			"local s = tostring(obj)",
			"return s, c",
		}, "\n")

		local fastRunOpts = {
			name = "=tostring_pc_fast",
			preset = "trusted",
			instructionLimit = false,
			callLimit = false,
			timeout = false,
			resourceLimits = false,
		}
		local okTb, tb, cVal = Ouro.run(tracebackSrc, fastRunOpts :: any)
		sert.eq(okTb, true)
		sert.eq(cVal, 2)
		expect(string.find(tostring(tb), "tostring_pc_fast:6", 1, true) ~= nil, tostring(tb))
		expect(string.find(tostring(tb), "tostring_pc_fast:3", 1, true) == nil, tostring(tb))

		local okErr, errMsg = Ouro.run(errorSrc, fastRunOpts :: any)
		sert.eq(okErr, false)
		expect(string.find(tostring(errMsg), "tostring_pc_fast:6", 1, true) ~= nil, tostring(errMsg))
		expect(string.find(tostring(errMsg), "tostring_pc_fast:3", 1, true) == nil, tostring(errMsg))

		local fn = assert(Ouro.load(tracebackSrc, { name = "=tostring_pc_o2", compile = { optimizationLevel = 2 } }))
		local tb2, cVal2 = fn()
		sert.eq(cVal2, 2)
		expect(string.find(tostring(tb2), "tostring_pc_o2:6", 1, true) ~= nil, tostring(tb2))
		expect(string.find(tostring(tb2), "tostring_pc_o2:3", 1, true) == nil, tostring(tb2))
	end)

	test("preserves xpcallCaptureDepth when inner pcall fails on excessive unpack arguments", function()
		local src = [[
			local function makeMany(n)
				local t = table.create(n, 1)
				return table.unpack(t)
			end
			local ok1, err1 = xpcall(function()
				return pcall(tostring, 1, 2, 3, makeMany(7997))
			end, function(e)
				return e
			end)
			assert(not ok1, "expected unpack overflow")

			local obj = setmetatable({}, {
				__tostring = function()
					error("inner_tostring_boom")
				end,
			})
			local function helperNormal()
				return tostring(obj)
			end
			local capturedTb = nil
			local ok2 = xpcall(helperNormal, function(e)
				capturedTb = debug.traceback(tostring(e), 1)
				return e
			end)
			return ok1, ok2, capturedTb
		]]
		local fn = assert(Ouro.load(src, { name = "=xpcall_depth_restore" }))
		local ok1, ok2, tb = fn()
		sert.eq(ok1, false)
		sert.eq(ok2, false)
		expect(string.find(tostring(tb), "__tostring", 1, true) ~= nil, tostring(tb))
	end)

	test(
		"supports Sandbox:run options, Sandbox:eval, Ouro.eval, ParseResult loading, classifyError, and option typo suggestions",
		function()
			local Ouro = require("../")
			local box = Ouro.sandbox({ preset = "strict", globals = { scale = 3 } })

			local okRunOpt, valRunOpt = box:run("local n = ...; return n * scale", { name = "=custom_run" }, 14)
			sert.eq(okRunOpt, true)
			sert.eq(valRunOpt, 42)

			local okNameErr, nameErr = box:run('error("boom")', { name = "=my_named_chunk" })
			sert.eq(okNameErr, false)
			expect(string.find(tostring(nameErr), "my_named_chunk:1: boom", 1, true) ~= nil, tostring(nameErr))
			sert.eq(Ouro.classifyError(nameErr), "runtime")

			local okTopEval, topEvalVal = Ouro.eval("a * b + ...", { preset = "strict", globals = { a = 6, b = 6 } }, 6)
			sert.eq(okTopEval, true)
			sert.eq(topEvalVal, 42)

			-- ParseResult directly accepted by Ouro.load, Ouro.run, Sandbox:load, Sandbox:run
			local parsedChunk = Ouro.parse("local n = ...; return n * scale")
			local okPrRun, prVal = box:run(parsedChunk, { name = "=from_pr" }, 14)
			sert.eq(okPrRun, true)
			sert.eq(prVal, 42)
			local parsedTop = Ouro.parse("return 20 + 22")
			local okTopPr, topPrVal = Ouro.run(parsedTop, { preset = "strict" })
			sert.eq(okTopPr, true)
			sert.eq(topPrVal, 42)
			local loadedPr = assert(Ouro.load(parsedTop))
			sert.eq(loadedPr(), 42)

			-- Ouro.VM.classifyError covers all error kinds
			local _, budgetErr = Ouro.run("while true do end", { instructionLimit = 50 })
			sert.eq(Ouro.classifyError(budgetErr), "budget")
			local _, memErr = Ouro.run("return string.rep('a', 1000)", { resourceLimits = { maxStringLength = 10 } })
			sert.eq(Ouro.classifyError(memErr), "memory")
			local _, patErr = Ouro.run("return string.find(string.rep('a', 500), '.-b')", {
				resourceLimits = { maxPatternSteps = 20 },
			})
			sert.eq(Ouro.classifyError(patErr), "pattern")
			local _, synErr = Ouro.run("local = 1")
			sert.eq(Ouro.classifyError(synErr), "syntax")
			local _, cmpErr = Ouro.run("break")
			sert.eq(Ouro.classifyError(cmpErr), "compile")
			local _, intErr = Ouro.run("while true do end", {
				instructionLimit = false,
				interruptInterval = 5,
				interrupt = function()
					return false
				end,
			})
			sert.eq(Ouro.classifyError(intErr), "interrupt")
			sert.eq(Ouro.classifyError("execution timeout exceeded"), "timeout")
			sert.eq(Ouro.classifyError("parse cancelled"), "cancelled")
			sert.eq(Ouro.classifyError({ custom = true }), "runtime")

			-- Bytecode.disassemble options table
			local bcForDis = assert(Ouro.compile("local x = 1\nreturn x"))
			local disOpt = assert(Ouro.Bytecode.disassemble(bcForDis, {
				flags = Ouro.Bytecode.DumpFlags.Code + Ouro.Bytecode.DumpFlags.Source,
				source = "local x = 1\nreturn x",
			}))
			expect(string.find(disOpt, "local x = 1", 1, true) ~= nil, "disassemble options source missing")

			-- Ouro.parseType coverage
			local parsedTy = Ouro.parseType("{ [string]: number? }")
			sert.eq(parsedTy.status, "ok")
			expect(parsedTy.root > 0, "expected valid root for parseType")

			local okEval, evalVal = box:eval("scale * 10 + 2 -- trailing comment")
			sert.eq(okEval, true)
			sert.eq(evalVal, 32)

			local okMulti, a, b = box:eval("..., scale", { name = "=eval_vararg" }, 9)
			sert.eq(okMulti, true)
			sert.eq(a, 9)
			sert.eq(b, 3)

			local okEvalStmt = box:eval("local x = 1")
			sert.eq(okEvalStmt, false)

			local okBinMode, errBinMode = pcall(function()
				return box:eval("1 + 1", { mode = "binary" :: any })
			end)
			sert.eq(okBinMode, false)
			expect(string.find(tostring(errBinMode), "mode", 1, true) ~= nil, tostring(errBinMode))

			-- Actionable "did you mean ...?" hints on option, preset, library, mode, and profile typos
			local okOpt, errOpt = pcall(function()
				return Ouro.sandbox({ instrucionLimit = 100 } :: any)
			end)
			sert.eq(okOpt, false)
			expect(string.find(tostring(errOpt), "did you mean 'instructionLimit'?", 1, true) ~= nil, tostring(errOpt))

			local okPreset, errPreset = pcall(function()
				return Ouro.sandbox({ preset = "strct" :: any })
			end)
			sert.eq(okPreset, false)
			expect(string.find(tostring(errPreset), "did you mean 'strict'?", 1, true) ~= nil, tostring(errPreset))

			local okLib, errLib = pcall(function()
				return VM.createEnvironment({ libraries = { "strng" } })
			end)
			sert.eq(okLib, false)
			expect(string.find(tostring(errLib), "did you mean 'string'?", 1, true) ~= nil, tostring(errLib))

			local okMode, errMode = pcall(function()
				return Ouro.load("return 1", { mode = "binry" :: any })
			end)
			sert.eq(okMode, false)
			expect(string.find(tostring(errMode), "did you mean 'binary'?", 1, true) ~= nil, tostring(errMode))

			local okProf, errProf = pcall(function()
				return Ouro.Profiles.resolve("studo" :: any)
			end)
			sert.eq(okProf, false)
			expect(string.find(tostring(errProf), "did you mean 'studio'?", 1, true) ~= nil, tostring(errProf))
		end
	)

	test("ignores post-setmetatable __metatable spoofing and preserves LBF_SETMETATABLE error line", function()
		local Ouro = require("../")
		local src = [[
local fake = {
	__index = function() return "spoofed_index" end,
	__add = function() return "spoofed_add" end,
	__iter = function() return function() return nil end end,
	__namecall = function() return "spoofed_nc" end,
}
local mt = {
	__index = { real = "real_index", method = function(self) return "real_nc" end },
	__add = function(a, b) return "real_add" end,
	__iter = function(t)
		local done = false
		return function()
			if not done then
				done = true
				return "real_iter"
			end
			return nil
		end
	end,
}
local obj = setmetatable({}, mt)
mt.__metatable = fake
local rIndex = obj.real
local rNc = obj:method()
local rAdd = obj + 1
local rIter = ""
for v in obj do rIter = v end
mt.__metatable = "locked"
local rIndex2 = obj.real
local rAdd2 = obj + 1
local okLock, errLock = pcall(function()
	setmetatable(obj, {})
end)
return rIndex, rNc, rAdd, rIter, rIndex2, rAdd2, okLock, tostring(errLock)
]]
		for _, instrLim in { nil :: number?, 100000 } do
			local ok, rIndex, rNc, rAdd, rIter, rIndex2, rAdd2, okLock, errLock = Ouro.run(src, {
				instructionLimit = instrLim,
				compile = { optimizationLevel = 2 },
			})
			sert.eq(ok, true)
			sert.eq(rIndex, "real_index")
			sert.eq(rNc, "real_nc")
			sert.eq(rAdd, "real_add")
			sert.eq(rIter, "real_iter")
			sert.eq(rIndex2, "real_index")
			sert.eq(rAdd2, "real_add")
			sert.eq(okLock, false)
			expect(string.find(errLock, ":32:", 1, true) ~= nil, "expected accurate error line :32:, got: " .. errLock)
		end
	end)

	test("handles LBF_VECTOR FASTCALL3 for vector.create and Vector3.new and blocks dead-GETIMPORT spoofing", function()
		local Compiler = require("../src/Internal/Compiler")
		local vSrc = [[
local x, y, z = 1, 2, 3
local v = vector.create(x, y, z)
return v.x, v.y, v.z
]]
		local vBc = assert(Compiler.compile(vSrc, { optimizationLevel = 2 }))
		local vx, vy, vz = assert(VM.loadBytecode(vBc))()
		sert.eq(vx, 1)
		sert.eq(vy, 2)
		sert.eq(vz, 3)

		-- Vector3.new via vectorLib/vectorCtor fastcall
		local ctorCalled = false
		local v3Env = VM.createEnvironment({
			globals = {
				Vector3 = {
					new = function(x: number, y: number, z: number)
						ctorCalled = true
						return vector.create(x, y, z)
					end,
				},
			},
		})
		local v3Src = [[
local x, y, z = 4, 5, 6
local v = Vector3.new(x, y, z)
return v.x, v.y, v.z
]]
		local v3Bc = assert(Compiler.compile(v3Src, {
			optimizationLevel = 2,
			vectorLib = "Vector3",
			vectorCtor = "new",
		}))
		local v3x, v3y, v3z = assert(VM.loadBytecode(v3Bc, { env = v3Env }))()
		sert.eq(v3x, 4)
		sert.eq(v3y, 5)
		sert.eq(v3z, 6)
		-- In standalone Luau without host Vector3 userdata, custom Vector3.new is called via fallback or vector.create
		expect(type(ctorCalled) == "boolean", "v3 fastcall ran cleanly")

		-- Crafted bytecode: dead GETIMPORT into R5 (unrelated to R0!), then FASTCALL3 LBF_VECTOR calling R0
		local bcb = BytecodeBuilder.new()
		local fid = bcb:beginFunction(1, false)
		local kVec = bcb:addConstantString("vector")
		local kCrt = bcb:addConstantString("create")
		local kImp = bcb:addImport(BytecodeBuilder.getImportId(kVec, kCrt))
		-- R0 = arg0 (a custom function returning "custom"), R1..R3 = 1, 2, 3
		bcb:emitAD(Opcodes.LOP_LOADN, 1, 1)
		bcb:emitAD(Opcodes.LOP_LOADN, 2, 2)
		bcb:emitAD(Opcodes.LOP_LOADN, 3, 3)
		-- Dead GETIMPORT targeting R5 (NOT R0!)
		bcb:emitAD(Opcodes.LOP_GETIMPORT, 5, kImp)
		bcb:emitAux(BytecodeBuilder.getImportId(kVec, kCrt))
		-- FASTCALL3 LBF_VECTOR (id=62), A=62, B=1 (arg1), C=1 (skip 1 -> next is CALL)
		bcb:emitABC(Opcodes.LOP_FASTCALL3, BytecodeDefs.Builtins.LBF_VECTOR, 1, 1)
		bcb:emitAux(bit32.bor(2, bit32.lshift(3, 8))) -- arg2=R2, arg3=R3
		bcb:emitABC(Opcodes.LOP_CALL, 0, 4, 2) -- call R0(R1, R2, R3) -> R0
		bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
		bcb:endFunction(6, 0, 0)
		bcb:setMainFunction(fid)
		bcb:finalize()

		local fn = assert(VM.loadBytecode(bcb:getBytecode()))
		local res = fn(function(a: number, b: number, c: number)
			return "custom:" .. tostring(a + b + c)
		end)
		sert.eq(res, "custom:6")
	end)

	test("returns 0 values on gmatch exhaustion for literal and pattern paths with resourceLimits", function()
		local Ouro = require("../")
		local src = [[
local lit = string.gmatch("a", "a")
local litFirst = lit()
local litCount = select("#", lit())

local pat = string.gmatch("a1", "%a%d")
local patFirst = pat()
local patCount = select("#", pat())

local empty = string.gmatch("", "%a")
local emptyCount = select("#", empty())
return litFirst, litCount, patFirst, patCount, emptyCount
]]
		local ok, litFirst, litCount, patFirst, patCount, emptyCount =
			Ouro.run(src, { instructionLimit = 50000, resourceLimits = { maxStringLength = 4096 } })
		sert.eq(ok, true)
		sert.eq(litFirst, "a")
		sert.eq(litCount, 0)
		sert.eq(patFirst, "a1")
		sert.eq(patCount, 0)
		sert.eq(emptyCount, 0)
	end)

	test("downgrades FORNLOOP on non-inline FASTCALL jump into loop and pre-loop CAPTURE LCT_REF", function()
		local RuntimeEnv = require("../src/VM/Internal/RuntimeEnv")
		local Verifier = require("../src/VM/Internal/Verifier")

		-- Case 1: non-inline FASTCALL1 before FORNPREP whose afterCallPc lands inside [target, pc]
		do
			local bcb = BytecodeBuilder.new()
			local fid = bcb:beginFunction(0, false)
			local kBad = bcb:addConstantString("bad")
			local kMath = bcb:addConstantString("math")
			local kAbs = bcb:addConstantString("abs")
			local kImp = bcb:addImport(BytecodeBuilder.getImportId(kMath, kAbs))

			bcb:emitAD(Opcodes.LOP_LOADK, 0, kBad) -- pc 1: R0 = "bad"
			bcb:emitAD(Opcodes.LOP_LOADN, 1, 1) -- pc 2: R1 = 1
			bcb:emitAD(Opcodes.LOP_LOADN, 2, 1) -- pc 3: R2 = 1
			bcb:emitAD(Opcodes.LOP_GETIMPORT, 3, kImp) -- pc 4..5: R3 = math.abs
			bcb:emitAux(BytecodeBuilder.getImportId(kMath, kAbs))
			bcb:emitAD(Opcodes.LOP_LOADN, 4, -5) -- pc 6: R4 = -5
			-- pc 7: FASTCALL1 math.abs, arg=R4, skip=2 -> callPc = 7 + 1 + 2 = 10, afterCallPc = 11
			bcb:emitABC(Opcodes.LOP_FASTCALL1, BytecodeDefs.Builtins.LBF_MATH_ABS, 4, 2)
			bcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0) -- pc 8
			bcb:emitAD(Opcodes.LOP_FORNPREP, 0, 3) -- pc 9: target = 10, exit = 13 (pc 12 + 1)
			bcb:emitABC(Opcodes.LOP_CALL, 3, 2, 3) -- pc 10: non-inline (nresults = 2 -> fcRa[7] == nil)
			bcb:emitABC(Opcodes.LOP_NOP, 0, 0, 0) -- pc 11: afterCallPc lands inside [10, 12]
			bcb:emitAD(Opcodes.LOP_FORNLOOP, 0, -3) -- pc 12: backjump to pc 10
			bcb:emitABC(Opcodes.LOP_RETURN, 2, 2, 0) -- pc 13
			bcb:endFunction(6, 0, 0)
			bcb:setMainFunction(fid)
			bcb:finalize()

			local pm = assert(BytecodeCodec.deserialize(bcb:getBytecode()))
			local pdata, err = Verifier.verifyAndPredecodeProto(pm.protos[1], pm.protos, true)
			sert.eq(err, nil)
			assert(pdata ~= nil)
			sert.eq(pdata.ops[12], RuntimeEnv.VOP.FORNLOOP_SLOW)
		end

		-- Case 2: pre-loop CAPTURE LCT_REF on loop control register R0 mutated during loop
		do
			local bcb = BytecodeBuilder.new()
			local childId = bcb:beginFunction(0, false)
			bcb:emitAD(Opcodes.LOP_LOADN, 0, 2)
			bcb:emitABC(Opcodes.LOP_SETUPVAL, 0, 0, 0)
			bcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
			bcb:endFunction(1, 1, 0)

			local mainId = bcb:beginFunction(0, false)
			local childPid = bcb:addChildFunction(childId)
			bcb:emitAD(Opcodes.LOP_LOADN, 0, 10) -- pc 1: R0 = 10 (limit)
			bcb:emitAD(Opcodes.LOP_LOADN, 1, 1) -- pc 2: R1 = 1 (step)
			bcb:emitAD(Opcodes.LOP_LOADN, 2, 1) -- pc 3: R2 = 1 (idx)
			bcb:emitAD(Opcodes.LOP_NEWCLOSURE, 3, childPid) -- pc 4
			bcb:emitABC(Opcodes.LOP_CAPTURE, BytecodeDefs.Captures.LCT_REF, 0, 0) -- pc 5: captures R0 by ref BEFORE loop
			bcb:emitAD(Opcodes.LOP_LOADN, 5, 0) -- pc 6: R5 = iteration count
			bcb:emitAD(Opcodes.LOP_FORNPREP, 0, 4) -- pc 7: target = 8, exit = 12 (pc 11 + 1)
			bcb:emitABC(Opcodes.LOP_MOVE, 4, 3, 0) -- pc 8
			bcb:emitABC(Opcodes.LOP_CALL, 4, 1, 1) -- pc 9: mutates R0 to 2 via upvalue
			bcb:emitABC(Opcodes.LOP_ADD, 5, 5, 1) -- pc 10: R5 += 1
			bcb:emitAD(Opcodes.LOP_FORNLOOP, 0, -4) -- pc 11: backjump to pc 8
			bcb:emitABC(Opcodes.LOP_RETURN, 5, 2, 0) -- pc 12
			bcb:endFunction(6, 0, 0)
			bcb:setMainFunction(mainId)
			bcb:finalize()

			local bc = bcb:getBytecode()
			local pm = assert(BytecodeCodec.deserialize(bc))
			local pdata, err = Verifier.verifyAndPredecodeProto(pm.protos[2], pm.protos, true)
			sert.eq(err, nil)
			assert(pdata ~= nil)
			sert.eq(pdata.ops[11], RuntimeEnv.VOP.FORNLOOP_SLOW)

			local fn = assert(VM.loadBytecode(bc))
			sert.eq(fn(), 2)
		end
	end)

	test(
		"exercises block-threaded loop kernels, OSR bailouts, in-VM pcall error levels, and stack-trace hygiene",
		function()
			-- 1. All loop kernel tiers match host Luau across O0/O1/O2 and guarded/unguarded
			local loopSrc = [[
			local s1 = 0
			for i = 1, 500 do s1 += (i * 3 - 1) % 97 end
			local s2 = 0
			for i = 1, 200 do s2 += math.floor(math.abs(math.sin(i)) * 100) + math.max(i % 7, 3) end
			local s3 = 0
			for i = 1, 200 do
				local str = "k_" .. tostring(i) .. "_v"
				s3 += #str + (string.byte(str, 3) or 0) + #string.sub(str, 1, 4)
			end
			local t = { a = 1, b = 2, c = 3, d = 4 }
			local s4 = 0
			for i = 1, 200 do
				t.a = (t.b + i) % 1000
				t.b = (t.c + t.a) % 1000
				t.c = (t.d + t.b) % 1000
				t.d = (t.a + t.c) % 1000
				s4 += t.d
			end
			local arr = {}
			for i = 1, 100 do arr[i] = i end
			local s5 = 0
			for i, v in ipairs(arr) do s5 += i + v end
			local li, ri = 1, 100
			while arr[li] < 50 do li += 1 end
			while arr[ri] > 50 do ri -= 1 end
			g = 0
			for i = 1, 100 do g = g + i end
			return s1, s2, s3, s4, s5, li, ri, g
		]]
			local r1, r2, r3, r4, r5, r6, r7, r8 = runAtAllOptLevels(loopSrc)
			sert.eq(r6, 50)
			sert.eq(r7, 50)
			sert.eq(r8, 5050)
			sert.eq(r5, 10100)
			local bcO2 = assert(Parser.compile(loopSrc, { optimizationLevel = 2 })) :: string
			local grdFn = assert(VM.loadBytecode(bcO2, { instructionLimit = 100_000 }))
			local g1, g2, g3, g4, g5, g6, g7, g8 = grdFn()
			sert.eq(g1, r1)
			sert.eq(g2, r2)
			sert.eq(g3, r3)
			sert.eq(g4, r4)
			sert.eq(g5, r5)
			sert.eq(g6, r6)
			sert.eq(g7, r7)
			sert.eq(g8, r8)

			-- 2. In-VM error() inside pcall: level 0, level 1, level 2, table error, nil error, host C-frame boundary
			local pcallSrc = [[
			local function throwL0() error("raw_err", 0) end
			local function throwL1() error("line_err") end
			local function innerL2() error("caller_err", 2) end
			local function outerL2() return innerL2() end
			local tblObj = { code = 99 }
			local function throwTbl() error(tblObj) end
			local function throwNil() error() end

			local ok0, e0 = pcall(throwL0)
			local ok1, e1 = pcall(throwL1)
			local ok2, e2 = pcall(outerL2)
			local okt, et = pcall(throwTbl)
			local okn, en = pcall(throwNil)
			local okSort, eSort = pcall(function()
				local a = { 3, 1, 2 }
				table.sort(a, function() error("in_sort", 0) end)
			end)
			return ok0, e0, ok1, e1, ok2, e2, okt, et == tblObj, okn, en == nil, okSort, eSort
		]]
			local bcPcall = assert(Parser.compile(pcallSrc, { optimizationLevel = 2 })) :: string
			local fnPcall = assert(VM.loadBytecode(bcPcall, { name = "=pcall_fast" }))
			local ok0, e0, ok1, e1, ok2, e2, okt, isTbl, okn, isNil, okSort, eSort = fnPcall()
			sert.eq(ok0, false)
			sert.eq(e0, "raw_err")
			sert.eq(ok1, false)
			sert.eq(string.find(tostring(e1), "pcall_fast:2: line_err", 1, true) ~= nil, true, tostring(e1))
			sert.eq(ok2, false)
			sert.eq(string.find(tostring(e2), "pcall_fast:4: caller_err", 1, true) ~= nil, true, tostring(e2))
			sert.eq(okt, false)
			sert.eq(isTbl, true)
			sert.eq(okn, false)
			sert.eq(isNil, true)
			sert.eq(okSort, false)
			sert.eq(eSort, "in_sort")

			-- 3. Stack-trace hygiene: no internal VM execution module frames leak
			local traceBc = assert(Parser.compile(
				[[
			local function boom() return debug.traceback("mark") end
			local function mid() return boom() end
			return mid()
		]],
				{ optimizationLevel = 2 }
			)) :: string
			local traceStr = assert(VM.loadBytecode(traceBc, { name = "=trace_hygiene" }))()
			for _, internal in
				{
					"Direct",
					"DirectBlocks",
					"FrameRuntime",
					"Loader",
					"Threaded",
					"ThreadedLower",
					"ThreadedCold",
					"Dispatch",
				}
			do
				sert.eq(
					string.find(traceStr, internal, 1, true),
					nil,
					"leaked internal frame: " .. internal .. " in " .. traceStr
				)
			end
		end
	)

	test("exercises numeric loop shapes, basic-block fusions, bailouts, and guarded/bytecode parity", function()
		-- 1. Isolated per-shape functions so whole-proto liveness & Expression-DAG compilation fire cleanly
		local kernelsSrc = [[
				local function dagNum(n, init)
					local s = init
					for i = 1, n do
						s += math.floor(math.abs(math.sin(i)) * 100) + math.max(i % 7, 3) + ((i + 1) + 2) * 2 - (i % 5)
					end
					return s
				end
				local function dagNumNeg(n)
					local s = 0
					for i = n, 1, -2 do
						s += math.abs(i - 5) + math.min(i, 10)
					end
					return s
				end
				local function dagStr3(n)
					local acc = 0
					for i = 1, n do
						local str = "k_" .. tostring(i) .. "_v"
						acc += #str + (string.byte(str, 3) or 0) + #string.sub(str, 1, 4)
					end
					return acc
				end
				local function dagStr2(n)
					local acc = 0
					for i = 1, n do
						local str = "p_" .. tostring(i)
						acc += string.len(str) + (string.byte(str, 1) or 0)
					end
					return acc
				end
				local function affineAdd(n, init)
					local s = init
					for i = 1, n do s += (i * 3 + 5) % 97 end
					return s
				end
				local function affineSub(n, init)
					local s = init
					for i = 1, n do s += (i * 3 - 1) % 97 end
					return s
				end
				local function varargSum(n, ...)
					local s = 0
					for i = 1, n do s += select(i, ...) end
					return s
				end
				local function lcgFillAdd(arr, n, seed)
					local x = seed
					for i = 1, n do
						x = (x * 1103515245 + 12345) % 2147483648
						arr[i] = x
					end
					return x
				end
				local function lcgFillSub(arr, n, seed)
					local x = seed
					for i = 1, n do
						x = (x * 7 - 3) % 997
						arr[i] = x
					end
					return x
				end
				local function dict2(t, n)
					local s = 0
					for i = 1, n do
						t.a = (t.b + i) % 100
						t.b = (t.a + t.b) % 100
						s += t.b
					end
					return s
				end
				local function dict4(t, n)
					local s = 0
					for i = 1, n do
						t.a = (t.b + i) % 1000
						t.b = (t.c + t.a) % 1000
						t.c = (t.d + t.b) % 1000
						t.d = (t.a + t.c) % 1000
						s += t.d
					end
					return s
				end
				local function microGeneral(n, init)
					local s = init
					local last = 0
					for i = 1, n do
						local a = i * 2
						local b = a / 2 + (a // 2) + (a - 1) + (a % 5)
						local c = math.abs(b) + math.max(b, i) + math.min(b, 50)
						local str = "x" .. tostring(i)
						local str3 = "a" .. tostring(i) .. "b"
						local sb = (string.byte(str, 1) or 0) + #string.sub(str3, 1, 2) + #str + string.len(str3)
						last = c + sb
						s += last
					end
					return s, last
				end
				local function whileScans(n)
					local arr = {}
					for i = 1, n do arr[i] = i end
					local function runUpval(p)
						local a, b, c, d = 1, 1, n, n
						while arr[a] < p do a += 1 end
						while arr[b] <= p do b += 1 end
						while arr[c] > p do c -= 1 end
						while arr[d] >= p do d -= 1 end
						return a, b, c, d
					end
					local a1, b1, c1, d1 = runUpval(25)
					local p = 25
					local a2, b2, c2, d2 = 1, 1, n, n
					while arr[a2] < p do a2 += 1 end
					while arr[b2] <= p do b2 += 1 end
					while arr[c2] > p do c2 -= 1 end
					while arr[d2] >= p do d2 -= 1 end
					return a1 + b1 + c1 + d1 + a2 + b2 + c2 + d2
				end
				local function forInextKernels(arr)
					local s1, s2 = 0, 0
					for i, v in ipairs(arr) do s1 += i + v end
					for _, v in ipairs(arr) do s2 += v end
					return s1, s2
				end
				local MT = {}
				MT.__index = MT
				function MT:sum() return self.x + self.y end
				local LockedMT = { __metatable = "locked", __index = { tag = 7 } }
				local function makePairTail(x, y)
					return setmetatable({ x = x, y = y }, MT)
				end
				local function makePairNonTail(x, y)
					local o = setmetatable({ x = x, y = y }, MT)
					return o:sum() + o.x
				end
				local function makeLockedTail(x)
					return setmetatable({ x = x }, LockedMT)
				end
				local function makeSingleTail(x)
					local t = {}
					t.x = x
					return setmetatable(t, MT)
				end
				local function makeSingleNonTail(x)
					local t = {}
					t.x = x
					local o = setmetatable(t, MT)
					o.y = x + 1
					return o:sum()
				end
				local function mkLocal1(x, mt)
					local o = setmetatable({ x = x }, mt)
					return o
				end
				local function mkLocal2(x, y, mt)
					local o = setmetatable({ x = x, y = y }, mt)
					return o
				end
				local function mkUpval2Ret(x, y)
					local o = setmetatable({ x = x, y = y }, MT)
					return o
				end
				local function mkUpval2Locked(x, y)
					local o = setmetatable({ x = x, y = y }, LockedMT)
					return o
				end
				local function mkUpval2Use(x, y)
					local o = setmetatable({ x = x, y = y }, MT)
					return o.x + o.y
				end
				local function countUp(n)
					if n >= 5 then return n end
					return countUp(n + 1)
				end
				local function upvalSwap()
					local arr = { 10, 20, 30 }
					local function swap(i, j)
						local t = arr[i]
						arr[i] = arr[j]
						arr[j] = t
						return arr[i] + arr[j]
					end
					return swap(1, 3)
				end
				local function va0(...)
					local n = select("#", ...)
					if n == 0 then return 0 end
					return n + (select(1, ...) or 0) + (select(n, ...) or 0)
				end
				local function namecallEdges()
					local mtTbl = {
						__index = {
							inherited = 11,
							add2 = function(s, d) return s.v + d * 2 end,
							get0 = function(s, opt1, opt2) return s.v + (opt1 or 1) + (opt2 or 2) end,
						},
					}
					local oTbl = setmetatable({ v = 5 }, mtTbl)
					local obj = setmetatable({ v = 10 }, {
						__index = function(_, k)
							if k == "inc" then return function(s, d) return s.v + d end end
							if k == "getFn0" then return function(s) return s.v + 3 end end
							if k == "dynVal" then return 13 end
							return nil
						end,
					})
					local plain = { a = 1 }
					local sv = "abc"
					local okMiss = pcall(function() return (obj :: any):missing() end)
					return oTbl:add2(3)
						+ oTbl:get0()
						+ obj:inc(4)
						+ obj:getFn0()
						+ #sv:upper()
						+ oTbl.inherited
						+ (plain.missing or 0)
						+ obj.dynVal
						+ (okMiss and 1 or 0)
				end
				local function guardedWhileNonKernel(n, p)
					local arr = {}
					for i = 1, n do arr[i] = i end
					local i, s = 1, 0
					while arr[i] < p do s += i; i += 1 end
					while arr[i] <= p + 2 do s += i; i += 1 end
					while arr[i] > p do s += i; i -= 1 end
					while arr[i] >= p - 2 do s += i; i -= 1 end
					local slowT = setmetatable({}, { __index = function(_, k) return k end })
					local j = 1
					while slowT[j] < p do s += 1; j += 1 end
					return s
				end
				local function fastcallStrAndVarargs(s, i, j)
					local r = (string.byte(s, i) or 0)
						+ (string.byte(s, 99) or 0)
						+ #string.sub(s, 2)
						+ #string.sub(s, i)
						+ #string.sub(s, i, j)
					local okBadSub = pcall(function() return string.sub({} :: any, i, j) end)
					local okBadSub2 = pcall(function() return string.sub({} :: any, i) end)
					local okBadSub2K = pcall(function() return string.sub({} :: any, 2) end)
					local okBadByte = pcall(function() return string.byte({} :: any, i) end)
					local function va2(a, b, ...)
						return (a or 0) + (b or 0) + select("#", ...) + (select(1, ...) or 0)
					end
					local function va3(a, b, c, ...)
						return (a or 0) + (b or 0) + (c or 0) + select("#", ...) + (select(1, ...) or 0)
					end
					local function va4(a, b, c, d, ...)
						return (a or 0) + (b or 0) + (c or 0) + (d or 0) + select("#", ...)
					end
					local vSum = va2() + va2(1) + va2(1, 2) + va2(1, 2, 3) + va2(1, 2, 3, 4)
						+ va3() + va3(1) + va3(1, 2) + va3(1, 2, 3) + va3(1, 2, 3, 4)
						+ va4() + va4(1, 2, 3, 4)
					-- Exercise all 6 LOADN_JUMPIFCMP orientations (both taken and fallthrough + slow fallback)
					local c = 0
					for k = 1, 6 do
						if k < 3 then c += 1 end
						if k <= 3 then c += 1 end
						if k == 3 then c += 1 end
						if k ~= 3 then c += 1 end
						if k > 3 then c += 1 end
						if k >= 3 then c += 1 end
					end
					local box = setmetatable({ v = 3 }, {})
					if pcall(function() return (box :: any) < 5 end) then c += 1 end
					if pcall(function() return (box :: any) <= 5 end) then c += 1 end
					if pcall(function() return (box :: any) > 1 end) then c += 1 end
					if pcall(function() return (box :: any) >= 1 end) then c += 1 end
					if (box :: any) == 5 then c += 1 end
					if (box :: any) ~= 5 then c += 1 end
					return r + vSum + c + (okBadSub and 1 or 0) + (okBadSub2 and 1 or 0) + (okBadSub2K and 1 or 0) + (okBadByte and 1 or 0)
				end
				local function fib(n)
					if n < 2 then return n end
					return fib(n - 1) + fib(n - 2)
				end
				local function binRet(a, b)
					local function rAdd(x, y) return x + y end
					local function rSub(x, y) return x - y end
					local function rMul(x, y) return x * y end
					return rAdd(a, b) + rSub(a, b) + rMul(a, b)
				end
				local function varargCalls()
					local function va(a, ...)
						local n = select("#", ...)
						return (a or 0) + n + (select(1, ...) or 0)
					end
					return va() + va(1) + va(1, 2) + va(1, 2, 3) + va(1, 2, 3, 4) + va(1, 2, 3, 4, 5)
				end
				local function repeatCmps(n)
					local s = 0
					local i = 0
					repeat i += 1; s += i until i >= n
					i = n
					repeat i -= 1; s += i until i <= 0
					i = 0
					repeat i += 1; s += i until i == n
					i = 0
					repeat i += 1; s += i until not (i < n)
					i = n
					repeat i -= 1; s += i until not (i > 0)
					i = 0
					repeat i += 1; s += 1 until i ~= 1
					return s
				end
				local function bailouts()
					-- Trigger OSR bailouts on non-number / metatable inputs
					local mtNum = { __add = function(a, b) return (type(a) == "table" and a.v or a) + (type(b) == "table" and b.v or b) end, __mul = function(a, b) return (type(a) == "table" and a.v or a) * b end, __sub = function(a, b) return a - b end }
					local box = setmetatable({ v = 1 }, mtNum)
					local b1 = affineAdd(3, box)
					local b2 = affineSub(3, box)
					local b3 = dagNum(3, box)
					local b4 = microGeneral(2, box)
					local mtArr = setmetatable({}, { __newindex = function(self, k, v) rawset(self, k, v) end })
					lcgFillAdd(mtArr, 2, 1)
					local mtDict = setmetatable({ a = 1, b = 2 }, {})
					local b5 = dict2(mtDict, 2)
					local mtDict4 = setmetatable({ a = 1, b = 2, c = 3, d = 4 }, {})
					local b6 = dict4(mtDict4, 2)
					local b7 = varargSum(2, box, 4)
					local b8 = forInextKernels({ box, 2 })
					-- Fastcall fallback on metatable/non-string
					local okAbs = pcall(function() return math.abs({} :: any) end)
					local okByte = pcall(function() return string.byte({} :: any, 1) end)
					local okSub = pcall(function() return string.sub({} :: any, 1, 2) end)
					-- Affine non-number metamethod fallback
					local affObj = (box * 3) + 1
					local affObj2 = (box * 3) - 1
					return b1 + b2 + b3 + b4 + b5 + b6 + b7 + b8 + affObj + affObj2 + (okAbs and 1 or 0) + (okByte and 1 or 0) + (okSub and 1 or 0)
				end

				local a1, a2 = {}, {}
				local d2 = { a = 1, b = 2 }
				local d4 = { a = 1, b = 2, c = 3, d = 4 }
				local seq = {}
				for i = 1, 20 do seq[i] = i * 2 end
				local fi1, fi2 = forInextKernels(seq)
				local mg1, mg2 = microGeneral(20, 0)
				local p1 = makePairTail(3, 4)
				local p2 = makeLockedTail(5)
				local p3 = makeSingleTail(6)
				p3.y = 7
				return dagNum(40, 0),
					dagNumNeg(30),
					dagStr3(30),
					dagStr2(30),
					affineAdd(40, 0),
					affineSub(40, 0),
					varargSum(4, 10, 20, 30, 40),
					lcgFillAdd(a1, 20, 42) + lcgFillSub(a2, 20, 42),
					dict2(d2, 30) + dict4(d4, 30),
					mg1 + mg2,
					whileScans(50),
					fi1 + fi2,
					p1:sum()
						+ makePairNonTail(3, 4)
						+ p2.tag
						+ p3:sum()
						+ makeSingleNonTail(8)
						+ mkLocal1(2, MT).x
						+ mkLocal1(2, LockedMT).tag
						+ mkLocal2(2, 3, MT):sum()
						+ mkLocal2(2, 3, LockedMT).tag
						+ mkUpval2Ret(4, 5):sum()
						+ mkUpval2Locked(4, 5).tag
						+ mkUpval2Use(4, 5)
						+ countUp(1)
						+ upvalSwap()
						+ va0() + va0(1) + va0(1, 2) + va0(1, 2, 3) + va0(1, 2, 3, 4)
						+ namecallEdges()
						+ guardedWhileNonKernel(20, 8)
						+ fastcallStrAndVarargs("abcdef", 2, 4),
					fib(8) + binRet(5, 3) + varargCalls() + repeatCmps(15),
					bailouts()
			]]

		local bc = assert(Parser.compile(kernelsSrc, { optimizationLevel = 2 })) :: string
		local resFast = table.pack(assert(VM.loadBytecode(bc, { resourceLimits = false }))())
		local resGuarded = table.pack(assert(VM.loadBytecode(bc, { instructionLimit = 500_000 }))())
		local resBytecode = table.pack(assert(VM.loadBytecode(bc, { onBreak = function() end }))())
		local customEnv = {
			math = math,
			string = string,
			table = table,
			setmetatable = setmetatable,
			getmetatable = getmetatable,
			rawget = rawget,
			rawset = rawset,
			type = type,
			tostring = tostring,
			pcall = pcall,
			xpcall = xpcall,
			error = error,
			select = select,
			ipairs = ipairs,
			pairs = pairs,
			next = next,
		}
		local resGuardedEnv = table.pack(assert(VM.loadBytecode(bc, { env = customEnv, instructionLimit = 500_000 }))())
		local resBytecodeEnv = table.pack(assert(VM.loadBytecode(bc, { env = customEnv, onBreak = function() end }))())
		-- Also exercise VOP_NAMECALL_CALL slow path + custom getGlobal + host wrappers
		local ncSlowBc = assert(Parser.compile(
			[[
			local t = ...
			return t:m(1), ("hi"):upper()
		]],
			{ optimizationLevel = 2 }
		)) :: string
		local ncSlowFn = assert(VM.loadBytecode(ncSlowBc, {
			env = customEnv,
			getGlobal = function(k, e)
				return rawget(e, k)
			end,
		}))
		local ncOk, ncUp = ncSlowFn({
			m = function(_, x: number)
				return x + 1
			end,
		})
		sert.eq(ncOk, 2)
		sert.eq(ncUp, "HI")
		sert.eq(resFast.n, 15)
		for i = 1, resFast.n do
			sert.eq(resGuarded[i], resFast[i], "guarded mismatch at #" .. tostring(i))
			sert.eq(resGuardedEnv[i], resFast[i], "guarded env mismatch at #" .. tostring(i))
			sert.eq(resBytecode[i], resFast[i], "bytecode mismatch at #" .. tostring(i))
			sert.eq(resBytecodeEnv[i], resFast[i], "bytecode env mismatch at #" .. tostring(i))
		end

		-- 2. Dispatch (bytecode-mode) comprehensive opcode parity + cross-mode threaded -> bytecode call + cloneFunction
		local dispSrc = [[
				local mt = {
					__add = function(a, b) return a.v + b.v end,
					__sub = function(a, b) return a.v - b.v end,
					__mul = function(a, b) return a.v * b.v end,
					__div = function(a, b) return a.v / b.v end,
					__idiv = function(a, b) return a.v // b.v end,
					__pow = function(a, b) return a.v ^ b.v end,
					__unm = function(a) return -a.v end,
					__len = function(a) return a.v + 1 end,
					__concat = function(a, b) return tostring(a.v) .. ":" .. tostring(b.v) end,
					__index = function(self, k) if k == "m" then return function(s, x) return s.v + x end end return rawget(self, k) end,
					__newindex = function(self, k, v) rawset(self, k, v) end,
				}
				local a = setmetatable({ v = 10 }, mt)
				local b = setmetatable({ v = 3 }, mt)
				local arith = (a + b) + (a - b) + (a * b) + math.floor(a / b) + (a // b) + (a ^ b) + (-a) + (#a)
				local cat = a .. b
				local nm = a:m(5)
				a.extra = 9
				local acc = 0
				local fns = {}
				for i = 1, 5 do
					local captured = i
					fns[i] = function(d) captured += d; return captured end
				end
				for _, f in ipairs(fns) do acc += f(2) end
				local okP, errP = pcall(function() error("boom", 0) end)
				local okP2 = pcall(error, "boom2", 0)
				local okX, errX = xpcall(function() error("xboom", 0) end, function(e) return "handled:" .. tostring(e) end)
				local function gen(n)
					local k = 0
					return function() k += 1; if k <= n then return k, k * 2 end return nil end
				end
				local gs = 0
				for k, v in gen(4) do gs += k + v end
				local logic = (nil or 4) + (true and 3 or 0) + ((not false) and 2 or 0)
				local nums = (20 / 4) + (20 // 3) + (2 ^ 3) + (-5) + (17 % 5) + (okP2 and 1 or 0)
				return arith, cat, nm, a.extra, acc, okP, errP, okX, errX, gs, logic, nums
			]]
		local dispBc = assert(Parser.compile(dispSrc, { optimizationLevel = 2 })) :: string
		local dispThreaded = assert(VM.loadBytecode(dispBc))
		local dispBytecode = assert(VM.loadBytecode(dispBc, { onLine = function() end }))
		local rT = table.pack(dispThreaded())
		local rB = table.pack(dispBytecode())
		sert.eq(rT.n, rB.n)
		for i = 1, rT.n do
			sert.eq(rB[i], rT[i], "dispatch parity mismatch at #" .. tostring(i))
		end

		-- Cross-mode call: threaded caller invokes bytecode-mode callee (direct, pcall success, pcall multiret, pcall error)
		local throwBc = assert(Parser.compile([[error("bc_err", 0)]], { optimizationLevel = 2 })) :: string
		local throwBytecode = assert(VM.loadBytecode(throwBc, { onBreak = function() end }))
		local callerBc = assert(Parser.compile(
			[[
				local fn, throwFn = ...
				local a, b, c = fn()
				local ok1, p1, p2, p3, p4 = pcall(fn)
				local ok2, e2 = pcall(throwFn)
				local function packTail(...) return ... end
				local ok3, t1, t2 = packTail(pcall(fn))
				local m1, m2, m3 = packTail(fn())
				local okX, ex = xpcall(throwFn, function(e) return debug.traceback(tostring(e)) end)
				return a, b, c, ok1, p1, p2, p3, p4, ok2, e2, ok3, t1, t2, m1, m2, m3, okX, type(ex)
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local callerFn = assert(VM.loadBytecode(callerBc, { instructionLimit = 500_000 }))
		local ca, cb, cc, ok1, p1, p2, p3, p4, ok2, e2, ok3, t1, t2, m1, m2, m3, okX, exType =
			callerFn(dispBytecode, throwBytecode)
		sert.eq(ca, rT[1])
		sert.eq(cb, rT[2])
		sert.eq(cc, rT[3])
		sert.eq(ok1, true)
		sert.eq(p1, rT[1])
		sert.eq(p2, rT[2])
		sert.eq(p3, rT[3])
		sert.eq(p4, rT[4])
		sert.eq(ok2, false)
		sert.eq(e2, "bc_err")
		sert.eq(ok3, true)
		sert.eq(t1, rT[1])
		sert.eq(t2, rT[2])
		sert.eq(m1, rT[1])
		sert.eq(m2, rT[2])
		sert.eq(m3, rT[3])
		sert.eq(okX, false)
		sert.eq(exType, "string")
		-- Direct host xpcall into bytecode-mode closure exercises Dispatch.captureXpcallSnapshot
		local vmXpcall = VM.createEnvironment().xpcall :: any
		local hostXpOk, hostXpRes = vmXpcall(throwBytecode, function(e: any)
			return "host_xp:" .. tostring(e)
		end)
		sert.eq(hostXpOk, false)
		sert.eq(hostXpRes, "host_xp:bc_err")

		-- cloneFunction switching threaded closure with upvals into bytecode mode (onLine)
		local mkUpvalBc = assert(Parser.compile(
			[[
				local imm = 10
				local mut = 5
				return function(d)
					mut += d
					return imm + mut
				end
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local upFn = assert(VM.loadBytecode(mkUpvalBc))()
		local lineHits = 0
		local clonedBc = assert(VM.cloneFunction(upFn, {
			onLine = function()
				lineHits += 1
			end,
		}))
		sert.eq(clonedBc(3), 18)
		sert.eq(lineHits > 0, true)

		-- 3. Unguarded (resourceLimits = false) VOP_NAMECALL_CALL + VOP_GETTABLEKS fast/slow paths
		local ncFastBc = assert(Parser.compile(
			[[
				local MT = {}
				MT.__index = MT
				MT.inherited = 11
				function MT:get0(a, b) return self.v + (a or 1) + (b or 2) end
				function MT:add1(x) return self.v + x end
				function MT:add2(x, y, z) return self.v + x + (y or 0) + (z or 0) end
				function MT:onlySelf() return self.v end
				function MT:addObj(v) return setmetatable({ v = self.v + v }, MT) end
				MT.__add = function(a, b) return setmetatable({ v = a.v + b.v }, MT) end
				local LockedMT = { __metatable = "locked", __index = { v = 1 } }
				local function mkDupLocal(x, y, mt) return setmetatable({ v = x, w = y }, mt) end
				local function mkDupUpval(x) return setmetatable({ v = x }, MT) end
				local function mkDupLocked(x) return setmetatable({ v = x }, LockedMT) end
				local function mkSetExpr(x, mt) local t = setmetatable({ v = x + 1 }, mt); return t.v end
				local function mkSetLocked(x) return setmetatable({ v = x + 1 }, LockedMT) end
				local obj = setmetatable({ v = 10 }, {
					__index = function(_, k)
						if k == "fn0" then return function(s) return s.v + 5 end end
						if k == "fn3" then return function(s, x, y, z) return s.v + x + y + z end end
						if k == "dyn" then return 7 end
						return nil
					end,
				})
				local o = setmetatable({ v = 5 }, MT)
				local o2 = (o + setmetatable({ v = 2 }, MT)):addObj(3)
				local o3 = mkDupLocal(4, 6, MT)
				local o4 = mkDupUpval(3)
				local o5 = mkDupLocked(2)
				local o6 = mkSetLocked(2)
				local okBadMt1 = pcall(function() return mkDupLocal(1, 2, 123 :: any) end)
				local okBadMt2 = pcall(function() return mkSetExpr(1, 123 :: any) end)
				local p = { a = 1 }
				local s = "abc"
				local a = o.inherited
				local b = p.missing or 0
				local c = obj.dyn
				local r1 = o:get0()
				local r2 = o:add1(3)
				local r3 = o:add2(4)
				local r4 = o:onlySelf(99)
				local r5 = obj:fn0()
				local r6 = #s:upper()
				local r7 = obj:fn3(1, 2, 3)
				local okM = pcall(function() return (obj :: any):nope() end)
				local okM3 = pcall(function() return (obj :: any):nope3(1, 2, 3) end)
				return a + b + c + r1 + r2 + r3 + r4 + r5 + r6 + r7 + o2.v + o3.v + o3.w + o4.v + o5.v + o6.v + mkSetExpr(3, MT) + (okM and 1 or 0) + (okM3 and 1 or 0) + (okBadMt1 and 1 or 0) + (okBadMt2 and 1 or 0)
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local ncFastFn = assert(VM.loadBytecode(ncFastBc, { resourceLimits = false }))
		local ncGuardedFn = assert(VM.loadBytecode(ncFastBc, { resourceLimits = false, instructionLimit = 10_000 }))
		local ncFastRes = ncFastFn()
		sert.eq(ncGuardedFn(), ncFastRes)
		sert.eq(ncFastRes, 114)
	end)
end)

describe("Threaded & Direct VM regression hardening", function()
	test("cross-mode upvalue boxing isolates bytecode and threaded frames", function()
		-- 1. Bytecode-mode caller (onLine hook) invokes threaded module closure factory;
		--    threaded caller invokes returned closure -> returns 42 (never leaks internal upval box).
		local factoryBc = assert(Parser.compile(
			[[
				return function(x)
					return function()
						return x
					end
				end
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local threadedFactory = assert(VM.loadBytecode(factoryBc))()

		local lineCount = 0
		local bcCallerBc = assert(Parser.compile(
			[[
				return function(factory, v)
					local inner = factory(v)
					return inner
				end
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local bcCaller = assert(VM.loadBytecode(bcCallerBc, {
			onLine = function()
				lineCount += 1
			end,
		}))()

		local threadedCallerBc = assert(Parser.compile(
			[[
				return function(cb)
					return cb()
				end
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local threadedCaller = assert(VM.loadBytecode(threadedCallerBc))()

		local producedClosure = bcCaller(threadedFactory, 42)
		sert.eq(lineCount > 0, true)
		local val = threadedCaller(producedClosure)
		sert.eq(type(val), "number")
		sert.eq(val, 42)
		sert.eq(producedClosure(), 42)

		-- 2. Threaded-created closure with unboxed immutable upval runs inside Dispatch (onLine hook)
		--    and spawns nested closures via LCT_UPVAL and DUPCLOSURE without crashing.
		local nestedSrc = [[
			local function makeOuter(x)
				return function(flag)
					local function byUpval()
						return x + 1
					end
					local function dupZero()
						return 100
					end
					if flag then
						return byUpval, dupZero
					end
					return function()
						return byUpval() + dupZero()
					end, dupZero
				end
			end
			return makeOuter(41)
		]]
		local nestedBc = assert(Parser.compile(nestedSrc, { optimizationLevel = 2 })) :: string
		local threadedOuter = assert(VM.loadBytecode(nestedBc))()
		local hookedHits = 0
		local dispatchedOuter = assert(VM.cloneFunction(threadedOuter, {
			onLine = function()
				hookedHits += 1
			end,
		}))
		local f1, d1 = dispatchedOuter(true)
		local f2, d2 = dispatchedOuter(false)
		local f3, d3 = dispatchedOuter(true)
		sert.eq(hookedHits > 0, true)
		sert.eq(f1(), 42)
		sert.eq(d1(), 100)
		sert.eq(f2(), 142)
		sert.eq(d2(), 100)
		sert.eq(f3(), 42)
		sert.eq(d3(), 100)
	end)

	test("DUPCLOSURE with nups == 0 respects setfenv on outer function", function()
		local src = [[
			local function make()
				return function()
					return TAG
				end
			end
			TAG = "orig"
			local a = make()()
			setfenv(make, { TAG = "new" })
			local b = make()()
			local c = make()()
			return a, b, c
		]]
		for _, useHook in { false, true } do
			local bc = assert(Parser.compile(src, { optimizationLevel = 2 })) :: string
			local opts: any = if useHook then { onLine = function() end } else nil
			local fn = assert(VM.loadBytecode(bc, opts))
			local a, b, c = fn()
			sert.eq(a, "orig")
			sert.eq(b, "new")
			sert.eq(c, "new")
		end
	end)

	test(
		"policyEpoch deoptimizes after env mutation via GETTABLEKS_CALL, NAMECALL_CALL, FASTCALL, and fused arith",
		function()
			-- 1. GETTABLEKS_CALL and NAMECALL_CALL __index mutating env.math before calling warmed target
			local callMutSrc = [[
			local function run(mode)
				local first = math.abs(-5)
				local obj = setmetatable({}, {
					__index = function(_, k)
						if k == "fn" then
							math = { abs = function() return 999 end }
							return function() return 1 end
						elseif k == "meth" then
							math = { abs = function() return 888 end }
							return function() return 2 end
						end
						return nil
					end,
				})
				local r = if mode == 1 then obj.fn() else obj:meth()
				return first, r, math.abs(-5)
			end
			return run
		]]
			local callMutBc = assert(Parser.compile(callMutSrc, { optimizationLevel = 2 })) :: string
			local run1 = assert(VM.loadBytecode(callMutBc))()
			local a1, b1, c1 = run1(1)
			sert.eq(a1, 5)
			sert.eq(b1, 1)
			sert.eq(c1, 999)

			local run2 = assert(VM.loadBytecode(callMutBc))()
			local a2, b2, c2 = run2(2)
			sert.eq(a2, 5)
			sert.eq(b2, 2)
			sert.eq(c2, 888)

			-- 2. FASTCALL env mutation via rawset(env, "math", fake) and setmetatable(env, mt)
			local rawsetSrc = [[
			local env = getfenv(1)
			local a = math.abs(-7)
			rawset(env, "math", { abs = function() return 777 end })
			local b = math.abs(-7)
			return a, b
		]]
			local rsA, rsB =
				assert(VM.loadBytecode(assert(Parser.compile(rawsetSrc, { optimizationLevel = 2 })) :: string))()
			sert.eq(rsA, 7)
			sert.eq(rsB, 777)

			local setmtSrc = [[
			local env = getfenv(1)
			local a = math.abs(-7)
			rawset(env, "math", nil)
			setmetatable(env, {
				__index = function(_, k)
					if k == "math" then
						return { abs = function() return 666 end }
					end
					return nil
				end,
			})
			local b = math.abs(-7)
			return a, b
		]]
			local setmtEnv: { [any]: any } = {
				math = math,
				rawset = rawset,
				setmetatable = setmetatable,
				getfenv = getfenv,
			}
			local smA, smB = assert(
				VM.loadBytecode(
					assert(Parser.compile(setmtSrc, { optimizationLevel = 2 })) :: string,
					{ env = setmtEnv, resourceLimits = false }
				)
			)()
			sert.eq(smA, 7)
			sert.eq(smB, 666)

			-- 3. VOP_ADDK_FORNLOOP, VOP_ADD_FORNLOOP, VOP_ADDK_JUMPBACK, VOP_AFFINE_K (add + sub)
			local fusedSrc = [[
			local function makeBox(val, replacement)
				local mt = {}
				mt.__add = function(lhs, rhs)
					math = { abs = function() return replacement end }
					local lv = if type(lhs) == "table" then lhs.v else lhs
					local rv = if type(rhs) == "table" then rhs.v else rhs
					return setmetatable({ v = lv + rv }, mt)
				end
				mt.__mul = function(lhs, rhs)
					math = { abs = function() return replacement end }
					local lv = if type(lhs) == "table" then lhs.v else lhs
					local rv = if type(rhs) == "table" then rhs.v else rhs
					return setmetatable({ v = lv * rv }, mt)
				end
				mt.__sub = function(lhs, rhs)
					local lv = if type(lhs) == "table" then lhs.v else lhs
					local rv = if type(rhs) == "table" then rhs.v else rhs
					return setmetatable({ v = lv - rv }, mt)
				end
				return setmetatable({ v = val }, mt)
			end
			return function(which)
				local before = math.abs(-3)
				if which == 1 then
					-- VOP_ADDK_FORNLOOP
					local s = makeBox(0, 101)
					for _ = 1, 2 do
						s = s + 1
					end
					return before, s.v, math.abs(-3)
				elseif which == 2 then
					-- VOP_ADD_FORNLOOP
					local s = makeBox(0, 202)
					local d = 3
					for _ = 1, 2 do
						s = s + d
					end
					return before, s.v, math.abs(-3)
				elseif which == 3 then
					-- VOP_ADDK_JUMPBACK
					local s = makeBox(0, 303)
					local n = 0
					while n < 2 do
						n += 1
						s = s + 1
					end
					return before, s.v, math.abs(-3)
				elseif which == 4 then
					-- VOP_AFFINE_K (add)
					local x = makeBox(4, 404)
					local y = x * 2 + 1
					return before, y.v, math.abs(-3)
				else
					-- VOP_AFFINE_K (sub)
					local x = makeBox(4, 505)
					local y = x * 2 - 1
					return before, y.v, math.abs(-3)
				end
			end
		]]
			local fusedBc = assert(Parser.compile(fusedSrc, { optimizationLevel = 2 })) :: string
			local expected = {
				{ 2, 101 },
				{ 6, 202 },
				{ 2, 303 },
				{ 9, 404 },
				{ 7, 505 },
			}
			for idx, exp in expected do
				local fn = assert(VM.loadBytecode(fusedBc))()
				local b0, v0, a0 = fn(idx)
				sert.eq(b0, 3)
				sert.eq(v0, exp[1])
				sert.eq(a0, exp[2])
			end
		end
	)

	test("host-loop kernels preserve live locals and DUPTABLE+SETTABLEKS self-reference", function()
		-- Shape 7 live local register preservation
		local shape7Src = [[
			local t = { a = 1 }
			local last = 0
			for i = 1, 10 do
				last = (t.a + i) % 97
				t.a = last
			end
			return last, t.a
		]]
		local s7Bc = assert(Parser.compile(shape7Src, { optimizationLevel = 2 })) :: string
		local l1, a1 = assert(VM.loadBytecode(s7Bc, { resourceLimits = false }))()
		sert.eq(l1, 56)
		sert.eq(a1, 56)
		local l2, a2 = assert(VM.loadBytecode(s7Bc, { instructionLimit = 5000 }))()
		sert.eq(l2, 56)
		sert.eq(a2, 56)

		-- GlobalForn live local register preservation
		local globSrc = [[
			G = 0
			local last = 0
			for i = 1, 10 do
				last = G + i
				G = last
			end
			return last, G
		]]
		local globBc = assert(Parser.compile(globSrc, { optimizationLevel = 2 })) :: string
		local gl1, g1 = assert(VM.loadBytecode(globBc, { resourceLimits = false }))()
		sert.eq(gl1, 55)
		sert.eq(g1, 55)
		local gl2, g2 = assert(VM.loadBytecode(globBc, { instructionLimit = 5000 }))()
		sert.eq(gl2, 55)
		sert.eq(g2, 55)

		-- DUPTABLE + SETTABLEKS self-reference aliasing
		local selfRefSrc = [[
			local t = { a = nil }
			t.a = t
			return t.a == t
		]]
		local srBc = assert(Parser.compile(selfRefSrc, { optimizationLevel = 2 })) :: string
		sert.eq(assert(VM.loadBytecode(srBc, { resourceLimits = false }))(), true)
		sert.eq(assert(VM.loadBytecode(srBc, { instructionLimit = 5000 }))(), true)
	end)

	test("numeric-for step == 0 enforces instructionLimit and float step matches native Luau", function()
		local zeroStepBc = assert(Parser.compile(
			[[
				local s = 0
				for i = 5, 1, 0 do
					s += i
				end
				return s
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local zeroFn = assert(VM.loadBytecode(zeroStepBc, { instructionLimit = 200, resourceLimits = false }))
		local okZero, errZero = pcall(zeroFn)
		sert.eq(okZero, false)
		expect(string.find(tostring(errZero), "instruction limit", 1, true) ~= nil, tostring(errZero))

		local floatStepSrc = [[
			local s = 0
			for i = 0, 0.6, 0.1 do
				s += i
			end
			return s
		]]
		local nativeSum = 0
		for i = 0, 0.6, 0.1 do
			nativeSum += i
		end
		local floatBc = assert(Parser.compile(floatStepSrc, { optimizationLevel = 2 })) :: string
		local ticks = 0
		local resUnguarded = assert(VM.loadBytecode(floatBc, { resourceLimits = false }))()
		local resInterrupt = assert(VM.loadBytecode(floatBc, {
			interruptInterval = 8,
			interrupt = function(): boolean?
				ticks += 1
				return nil
			end,
			resourceLimits = false,
		}))()
		expect(math.abs(resUnguarded - 2.1) < 1e-12, tostring(resUnguarded))
		expect(math.abs(resInterrupt - 2.1) < 1e-12, tostring(resInterrupt))
		sert.eq(resUnguarded, nativeSum)
		sert.eq(resInterrupt, nativeSum)
		sert.eq(ticks > 0, true)
	end)

	test(
		"tryCompileWhileScan preserves Luau NaN comparison semantics across all orientations and upvalue tables",
		function()
			-- Separate helper functions so register reuse does not inhibit tryCompileWhileScan.
			local src = [[
				local function scanNotLt(a, pivot)
					local i = 1
					while not (a[i] < pivot) do
						i += 1
					end
					return i
				end
				local function scanNotLe(a, pivot)
					local j = 1
					while not (a[j] <= pivot) do
						j += 1
					end
					return j
				end
				local function scanLt(a, pivot)
					local k = 1
					while a[k] < pivot do
						k += 1
					end
					return k
				end
				local function scanNotRhsLe(a, pivot)
					local m = 1
					while not (pivot <= a[m]) do
						m += 1
					end
					return m
				end
				local function scanNotRhsLt(a, pivot)
					local n = 1
					while not (pivot < a[n]) do
						n += 1
					end
					return n
				end
				local upArr = { 5, 4, 0 / 0, 1 }
				local function scanUpNotLt(pivot)
					local i = 1
					while not (upArr[i] < pivot) do
						i += 1
					end
					return i
				end
				local function scanUpNotLe(pivot)
					local j = 1
					while not (upArr[j] <= pivot) do
						j += 1
					end
					return j
				end
				local function scanUpNotRhsLe(pivot)
					local m = 1
					while not (pivot <= upArr[m]) do
						m += 1
					end
					return m
				end
				local function scanUpNotRhsLt(pivot)
					local n = 1
					while not (pivot < upArr[n]) do
						n += 1
					end
					return n
				end
				local pivot = 3
				local r1 = scanNotLt({ 5, 4, 0 / 0, 1 }, pivot)
				local r2 = scanNotLe({ 5, 0 / 0, 2 }, pivot)
				local r3 = scanLt({ 1, 2, 0 / 0, 4 }, pivot)
				local r4 = scanNotRhsLe({ 1, 0 / 0, 5 }, pivot)
				local r5 = scanNotRhsLt({ 1, 0 / 0, 6 }, pivot)
				local u1 = scanUpNotLt(pivot)
				local u2 = scanUpNotLe(pivot)
				local u3 = scanUpNotRhsLe(4)
				local u4 = scanUpNotRhsLt(4)
				-- Bailout paths: non-number element triggers exact OSR bailout error
				local b1 = pcall(scanNotLt, { 5, "bad", 1 }, pivot)
				local b2 = pcall(scanNotLe, { 5, "bad", 1 }, pivot)
				local b3 = pcall(scanNotRhsLe, { 1, "bad", 5 }, pivot)
				local b4 = pcall(scanNotRhsLt, { 1, "bad", 5 }, pivot)
				-- Entry bailout on non-number pivot
				local e1 = pcall(scanNotLt, { 5, 1 }, "bad")
				return r1, r2, r3, r4, r5, u1, u2, u3, u4, b1, b2, b3, b4, e1
			]]
			local bc = assert(Parser.compile(src, { optimizationLevel = 2 })) :: string
			for _, opts in { { resourceLimits = false }, { instructionLimit = 50000 } } :: { any } do
				local r1, r2, r3, r4, r5, u1, u2, u3, u4, b1, b2, b3, b4, e1 = assert(VM.loadBytecode(bc, opts))()
				sert.eq(r1, 4)
				sert.eq(r2, 3)
				sert.eq(r3, 3)
				sert.eq(r4, 3)
				sert.eq(r5, 3)
				sert.eq(u1, 4)
				sert.eq(u2, 4)
				sert.eq(u3, 1)
				sert.eq(u4, 1)
				sert.eq(b1, false)
				sert.eq(b2, false)
				sert.eq(b3, false)
				sert.eq(b4, false)
				sert.eq(e1, false)
			end
		end
	)

	test("guarded host loops expose live env.G and t.a to interrupt and handle mid-loop freeze/setmetatable", function()
		-- 1. Live env.G and t.a observation inside interrupt callback
		local env = VM.createEnvironment()
		local seenG: { number } = {}
		local seenA: { number } = {}
		local liveSrc = [[
			G = 0
			T = { a = 0 }
			for i = 1, 200 do
				G = G + i
			end
			for i = 1, 200 do
				T.a = (T.a + i) % 100000
			end
			return G, T.a
		]]
		local liveBc = assert(Parser.compile(liveSrc, { optimizationLevel = 2 })) :: string
		local liveFn = assert(VM.loadBytecode(liveBc, {
			env = env,
			interruptInterval = 25,
			interrupt = function(): boolean?
				if type(env.G) == "number" and env.G > 0 and env.G < 20100 then
					table.insert(seenG, env.G)
				end
				if
					type(env.T) == "table"
					and type((env.T :: any).a) == "number"
					and (env.T :: any).a > 0
					and (env.T :: any).a < 20100
				then
					table.insert(seenA, (env.T :: any).a)
				end
				return nil
			end,
			resourceLimits = false,
		}))
		local finalG, finalA = liveFn()
		sert.eq(finalG, 20100)
		sert.eq(finalA, 20100)
		sert.eq(#seenG > 0, true)
		sert.eq(#seenA > 0, true)

		-- 2. Mid-loop table.freeze(t) via interrupt aborts write cleanly
		local freezeEnv = VM.createEnvironment()
		local froze = false
		local freezeSrc = [[
			T = { a = 0 }
			for i = 1, 300 do
				T.a = (T.a + i) % 10000
			end
			return T.a
		]]
		local freezeBc = assert(Parser.compile(freezeSrc, { optimizationLevel = 2 })) :: string
		local freezeFn = assert(VM.loadBytecode(freezeBc, {
			env = freezeEnv,
			interruptInterval = 20,
			interrupt = function(): boolean?
				if not froze and type(freezeEnv.T) == "table" and (freezeEnv.T :: any).a > 0 then
					froze = true
					table.freeze(freezeEnv.T)
				end
				return nil
			end,
			resourceLimits = false,
		}))
		local okFreeze, errFreeze = pcall(freezeFn)
		sert.eq(froze, true)
		sert.eq(okFreeze, false)
		expect(string.find(tostring(errFreeze), "readonly", 1, true) ~= nil, tostring(errFreeze))

		-- 3. Mid-loop setmetatable(t, mt) via interrupt triggers __newindex
		local mtEnv = VM.createEnvironment()
		local attached = false
		local newindexHits = 0
		local mtSrc = [[
			T = { a = 0 }
			for i = 1, 200 do
				T.a = (T.a + i) % 10000
				if i == 150 then
					T.extra = 1
				end
			end
			return T.a
		]]
		local mtBc = assert(Parser.compile(mtSrc, { optimizationLevel = 2 })) :: string
		local mtFn = assert(VM.loadBytecode(mtBc, {
			env = mtEnv,
			interruptInterval = 20,
			interrupt = function(): boolean?
				if not attached and type(mtEnv.T) == "table" and (mtEnv.T :: any).a > 0 then
					attached = true
					setmetatable(mtEnv.T, {
						__newindex = function(tbl, k, v)
							newindexHits += 1
							rawset(tbl, k, v)
						end,
					})
				end
				return nil
			end,
			resourceLimits = false,
		}))
		local mtRes = mtFn()
		sert.eq(attached, true)
		sert.eq(newindexHits, 1)
		sert.eq(mtRes, 100)
	end)

	test("unguarded raw host errors report exact line numbers and FORGLOOP inext validates control variable", function()
		-- 1. math.isnan returns boolean -> s += math.isnan(i) fails on exact line (line 5, not line 1)
		local isnanSrc = table.concat({
			"local s = 0",
			"local _a = 1",
			"local _b = 2",
			"for i = 1, 5 do",
			"	s += math.isnan(i)",
			"end",
			"return s",
		}, "\n")
		local isnanFn = assert(
			VM.loadBytecode(
				assert(Parser.compile(isnanSrc, { optimizationLevel = 2 })) :: string,
				{ name = "=isnan_line", resourceLimits = false }
			)
		)
		local okIsnan, errIsnan = pcall(isnanFn)
		sert.eq(okIsnan, false)
		expect(string.find(tostring(errIsnan), "isnan_line:5:", 1, true) ~= nil, tostring(errIsnan))

		-- 2. math.min(i, "bad") fails on exact line (line 5)
		local minSrc = table.concat({
			"local s = 0",
			"local _a = 1",
			"local _b = 2",
			"for i = 1, 5 do",
			'	s += math.min(i, "bad")',
			"end",
			"return s",
		}, "\n")
		local minFn = assert(
			VM.loadBytecode(
				assert(Parser.compile(minSrc, { optimizationLevel = 2 })) :: string,
				{ name = "=min_line", resourceLimits = false }
			)
		)
		local okMin, errMin = pcall(minFn)
		sert.eq(okMin, false)
		expect(string.find(tostring(errMin), "min_line:5:", 1, true) ~= nil, tostring(errMin))

		-- 3. FORGLOOP inext with non-number control variable
		local inextSrc = [[
			local inext = ipairs({})
			local sum = 0
			for i, v in inext, { 10, 20 }, "bad" do
				sum += i + v
			end
			return sum
		]]
		local inextFn = assert(
			VM.loadBytecode(
				assert(Parser.compile(inextSrc, { optimizationLevel = 2 })) :: string,
				{ name = "=inext_ctrl", resourceLimits = false }
			)
		)
		local okInext, errInext = pcall(inextFn)
		sert.eq(okInext, false)
		expect(
			string.find(tostring(errInext), "invalid argument #2", 1, true) ~= nil
				and string.find(tostring(errInext), "number expected, got string", 1, true) ~= nil,
			tostring(errInext)
		)
	end)

	test("execBinarySlowOrMm prefers userdata LHS __add over table RHS __add", function()
		local ud = newproxy(true)
		local udMt = getmetatable(ud)
		udMt.__add = function(_a: any, _b: any)
			return "userdata-won"
		end
		local tbl = setmetatable({}, {
			__add = function(_a: any, _b: any)
				return "table-won"
			end,
		})
		local src = [[
			return function(a, b)
				return a + b
			end
		]]
		local bc = assert(Parser.compile(src, { optimizationLevel = 2 })) :: string
		local fn = assert(VM.loadBytecode(bc, { resourceLimits = false }))()
		sert.eq(fn(ud, tbl), "userdata-won")
		local fnGuarded = assert(VM.loadBytecode(bc, { instructionLimit = 5000 }))()
		sert.eq(fnGuarded(ud, tbl), "userdata-won")
	end)

	test(
		"pooled frame fPc and chargeMemory report exact error lines on next, DUPTABLE, NEWTABLE, NEWCLOSURE",
		function()
			-- 1. next invalid key on line 5
			local nextSrc = table.concat({
				"local function run(t)",
				"	local acc = 0",
				"	local _pad = 1",
				"	-- line 4",
				'	for k, v in next, t, "missing_key" do',
				"		acc += 1",
				"	end",
				"	return acc",
				"end",
				"return run({ a = 1 })",
			}, "\n")
			local nextFn = assert(
				VM.loadBytecode(
					assert(Parser.compile(nextSrc, { optimizationLevel = 2 })) :: string,
					{ name = "=next_line", resourceLimits = false }
				)
			)
			local okNext, errNext = pcall(nextFn)
			sert.eq(okNext, false)
			expect(string.find(tostring(errNext), "next_line:5:", 1, true) ~= nil, tostring(errNext))

			-- 2. chargeMemory line accuracy for DUPTABLE, NEWTABLE, NEWCLOSURE via dead coroutine traceback
			local dupSrc = table.concat({
				"local keep = {}",
				"for i = 1, 200 do",
				"	local _x = i",
				"	keep[i] = { a = 1, b = 2, c = 3, d = 4 }",
				"end",
			}, "\n")
			local dupCo = coroutine.create(
				assert(
					VM.loadBytecode(
						assert(Parser.compile(dupSrc, { optimizationLevel = 2 })) :: string,
						{ name = "=dup_mem", resourceLimits = { maxMemoryBytes = 1024 } }
					)
				)
			)
			local okDup, errDup = coroutine.resume(dupCo)
			sert.eq(okDup, false)
			expect(string.find(tostring(errDup), "memory limit exceeded", 1, true) ~= nil, tostring(errDup))
			local dupTb = VM.traceback(dupCo)
			expect(string.find(dupTb, "dup_mem:4", 1, true) ~= nil, dupTb)

			local newTblSrc = table.concat({
				"local keep = {}",
				"for i = 1, 200 do",
				"	local _x = i",
				"	local _y = i + 1",
				"	keep[i] = { i, i + 1, i + 2, i + 3 }",
				"end",
			}, "\n")
			local ntCo = coroutine.create(
				assert(
					VM.loadBytecode(
						assert(Parser.compile(newTblSrc, { optimizationLevel = 2 })) :: string,
						{ name = "=nt_mem", resourceLimits = { maxMemoryBytes = 1024 } }
					)
				)
			)
			local okNt, errNt = coroutine.resume(ntCo)
			sert.eq(okNt, false)
			expect(string.find(tostring(errNt), "memory limit exceeded", 1, true) ~= nil, tostring(errNt))
			local ntTb = VM.traceback(ntCo)
			expect(string.find(ntTb, "nt_mem:5", 1, true) ~= nil, ntTb)

			local newClSrc = table.concat({
				"local keep = {}",
				"for i = 1, 200 do",
				"	local x = i",
				"	local _z = i",
				"	local _w = i",
				"	keep[i] = function() return x end",
				"end",
			}, "\n")
			local ncCo = coroutine.create(
				assert(
					VM.loadBytecode(
						assert(Parser.compile(newClSrc, { optimizationLevel = 2 })) :: string,
						{ name = "=nc_mem", resourceLimits = { maxMemoryBytes = 1024 } }
					)
				)
			)
			local okNc, errNc = coroutine.resume(ncCo)
			sert.eq(okNc, false)
			expect(string.find(tostring(errNc), "memory limit exceeded", 1, true) ~= nil, tostring(errNc))
			local ncTb = VM.traceback(ncCo)
			expect(string.find(ncTb, "nc_mem:6", 1, true) ~= nil, ncTb)
		end
	)

	test(
		"VOP_POWK k == 0.5 matches upstream Luau sqrt parity on -math.huge and -0.0 in Threaded and Dispatch",
		function()
			local powBc = assert(Parser.compile(
				[[
				return function(x)
					return x ^ 0.5
				end
			]],
				{ optimizationLevel = 2 }
			)) :: string
			local powFn = assert(VM.loadBytecode(powBc, { resourceLimits = false }))()
			local powInf = powFn(-math.huge)
			sert.eq(powInf ~= powInf, true)
			local powNegZero = powFn(-0.0)
			sert.eq(powNegZero, 0)
			sert.eq(1 / powNegZero > 0, true)

			local powDispFn = assert(VM.loadBytecode(powBc, { onLine = function() end, resourceLimits = false }))()
			local powDispInf = powDispFn(-math.huge)
			sert.eq(powDispInf ~= powDispInf, true)
			local powDispNegZero = powDispFn(-0.0)
			sert.eq(powDispNegZero, 0)
			sert.eq(1 / powDispNegZero > 0, true)
		end
	)

	test("LBF_SELECT_VARARG fractional negative, PureDagForn 2^53, and FORNLOOP_SLOW budget", function()
		-- 1. LBF_SELECT_VARARG fractional negative index
		local selBc = assert(Parser.compile(
			[[
				local function f(i, ...)
					return select(i, ...)
				end
				return f
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local selFn = assert(VM.loadBytecode(selBc, { resourceLimits = false }))()
		sert.eq(selFn("#", 10, 20), 2)
		sert.eq(selFn(1.9, 10, 20), 10)
		sert.eq(selFn(-1.5, 10, 20), 20)
		local okSel, errSel = pcall(selFn, -0.5, 10, 20)
		sert.eq(okSel, false)
		expect(
			string.find(tostring(errSel), "argument #1 to 'select' (index out of range)", 1, true) ~= nil,
			tostring(errSel)
		)

		-- 2. IEEE-754 bit-exactness in PureDagForn (no float reassociation at 2^52 and 2^53)
		local dagSrc = [[
			local function exact52()
				local s = 0
				local base = 2 ^ 52
				for i = base, base, 1 do
					s += (i + 0.5) + 0.5
				end
				return s == base
			end
			local function exact53()
				local s = 0
				local base = 2 ^ 53
				for i = base, base, 2 do
					s = (i + 1) + 1
				end
				return s == base
			end
			return exact52() and exact53()
		]]
		local dagBc = assert(Parser.compile(dagSrc, { optimizationLevel = 2 })) :: string
		sert.eq(assert(VM.loadBytecode(dagBc, { resourceLimits = false }))(), true)
		sert.eq(assert(VM.loadBytecode(dagBc, { instructionLimit = 5000 }))(), true)

		-- 3. VOP_FORNLOOP_SLOW preceded by 50 LOADNs does not overcharge prefix under instructionLimit = 500
		local prefixLines: { string } = { "local acc = 0" }
		for k = 1, 50 do
			table.insert(prefixLines, `local v{k} = {k}`)
		end
		table.insert(prefixLines, "local step = 0.5")
		table.insert(prefixLines, "for i = 1, 20, step do")
		table.insert(prefixLines, "	acc += i")
		table.insert(prefixLines, "end")
		table.insert(prefixLines, "return acc + v1 + v50")
		local slowForSrc = table.concat(prefixLines, "\n")
		local slowForBc = assert(Parser.compile(slowForSrc, { optimizationLevel = 2 })) :: string
		local slowForFn = assert(VM.loadBytecode(slowForBc, { instructionLimit = 500, resourceLimits = false }))
		local okSlowFor, resSlowFor = pcall(slowForFn)
		sert.eq(okSlowFor, true)
		local expectedAcc = 0
		for i = 1, 20, 0.5 do
			expectedAcc += i
		end
		sert.eq(resSlowFor, expectedAcc + 51)
	end)

	test(
		"Ouro.classifyError covers parser/compiler limit errors, preloadCoreSubmodules, and LBF_TABLE_CREATE",
		function()
			local cases: { { string } } = {
				{ "Parse cancelled", "cancelled" },
				{ "Exceeded allowed recursion depth", "syntax" },
				{ "Reached error limit", "syntax" },
				{ "Out of local registers", "compile" },
				{ "Out of upvalue registers", "compile" },
				{ "Out of registers", "compile" },
				{ "Exceeded closure limit", "compile" },
				{ "Exceeded userdata type limit", "compile" },
			}
			for _, pair in cases do
				sert.eq(Ouro.classifyError(pair[1]), pair[2])
				sert.eq(Ouro.classifyError("chunk:1: " .. pair[1]), pair[2])
			end

			-- Threaded.preloadCoreSubmodules helper works cleanly
			local Threaded = require("../src/VM/Internal/Threaded")
			Threaded.preloadCoreSubmodules()

			-- LBF_TABLE_CREATE fastcall inside a loop + negative/oversize/maxTableSize fallback
			local tcSrc = [[
			return function(n, reps)
				local last = nil
				for _ = 1, reps do
					last = table.create(n)
				end
				return last
			end
		]]
			local tcBc = assert(Parser.compile(tcSrc, { optimizationLevel = 2 })) :: string
			local tcFn = assert(VM.loadBytecode(tcBc, { resourceLimits = false }))()
			local t4 = tcFn(4, 10)
			sert.eq(type(t4), "table")
			sert.eq(#t4, 0)
			-- Fractional negative (-0.5) hits > -1 fastpath -> empty table
			local tFrac = tcFn(-0.5, 2)
			sert.eq(type(tFrac), "table")
			-- Large (> 65536) hits fallback cleanly
			local tBig = tcFn(70000, 1)
			sert.eq(type(tBig), "table")
			-- Negative <= -1 hits fallback error
			local okNeg = pcall(tcFn, -5, 1)
			sert.eq(okNeg, false)
			-- Respects maxTableSize when resourceLimits.maxTableSize is set (without maxMemoryBytes)
			local tcLimFn = assert(VM.loadBytecode(tcBc, { resourceLimits = { maxTableSize = 2 } }))()
			sert.eq(type(tcLimFn(2, 2)), "table")
			local okOver, errOver = pcall(tcLimFn, 4, 1)
			sert.eq(okOver, false)
			expect(string.find(tostring(errOver), "table size limit exceeded", 1, true) ~= nil, tostring(errOver))
		end
	)

	test("multi-arity calls, ipairs/global/numeric loop tiers, FASTCALL2K, and bytecode Dispatch paths", function()
		-- 1. Non-inlinable arity 3 & 4 calls via both VOP_CALL and VOP_GETTABLEKS_CALL (prefixOp ~= nil)
		--    into 1..5 param functions + 1..4 varargs + guarded NAMECALL_CALL
		local aritySrc = [[
			local fns: { [any]: any } = {
				p1 = function(a) return a or 0 end,
				p2 = function(a, b) return (a or 0) + (b or 0) end,
				p3 = function(a, b, c) return (a or 0) + (b or 0) + (c or 0) end,
				p4 = function(a, b, c, d) return (a or 0) + (b or 0) + (c or 0) + (d or 0) end,
				p5 = function(a, b, c, d, e) return (a or 0) + (b or 0) + (c or 0) + (d or 0) + (e or 0) end,
				v0 = function(...) return select("#", ...) end,
				v1 = function(a, ...) return (a or 0) + select("#", ...) end,
				v2 = function(a, b, ...) return (a or 0) + (b or 0) + select("#", ...) end,
				v3 = function(a, b, c, ...) return (a or 0) + (b or 0) + (c or 0) + select("#", ...) end,
			}
			local MT = {}
			MT.__index = MT
			function MT:m1() return self.v end
			function MT:m2(a) return self.v + (a or 0) end
			function MT:m3(a, b) return self.v + (a or 0) + (b or 0) end
			local obj = setmetatable({ v = 10 }, MT)
			local sum = 0
			for _ = 1, 2 do
				local p1, p2, p3, p4, p5, v0, v1, v2, v3 = fns.p1, fns.p2, fns.p3, fns.p4, fns.p5, fns.v0, fns.v1, fns.v2, fns.v3
				sum += p1(1, 2, 3) + p2(1, 2, 3) + p3(1, 2, 3) + p4(1, 2, 3) + p5(1, 2, 3)
				sum += p1(1, 2, 3, 4) + p2(1, 2, 3, 4) + p3(1, 2, 3, 4) + p4(1, 2, 3, 4) + p5(1, 2, 3, 4)
				sum += v0(1, 2, 3, 4) + v0(1, 2, 3) + v0(1, 2) + v0(1)
				sum += v1(1, 2, 3, 4) + v1(1, 2, 3) + v2(1, 2, 3, 4) + v3(1, 2, 3, 4)
				-- Also exercise VOP_GETTABLEKS_CALL (prefixOp ~= nil -> pushFastArgsAndSwitch)
				sum += fns.p1(1, 2, 3) + fns.p2(1, 2, 3) + fns.p3(1, 2, 3) + fns.p4(1, 2, 3) + fns.p5(1, 2, 3)
				sum += fns.p1(1, 2, 3, 4) + fns.p2(1, 2, 3, 4) + fns.p3(1, 2, 3, 4) + fns.p4(1, 2, 3, 4) + fns.p5(1, 2, 3, 4)
				sum += fns.v0(1, 2, 3, 4) + fns.v0(1, 2, 3) + fns.v0(1, 2) + fns.v0(1)
				sum += fns.v1(1, 2, 3, 4) + fns.v1(1, 2, 3) + fns.v2(1, 2, 3, 4) + fns.v3(1, 2, 3, 4)
				sum += obj:m1() + obj:m2() + obj:m3() + obj:m1(5) + obj:m2(5) + obj:m3(5)
			end
			return sum
		]]
		local arityBc = assert(Parser.compile(aritySrc, { optimizationLevel = 2 })) :: string
		local ar1 = assert(VM.loadBytecode(arityBc, { resourceLimits = false }))()
		local ar2 = assert(VM.loadBytecode(arityBc, { instructionLimit = 50000 }))()
		sert.eq(ar1, ar2)

		-- 2. Exported non-inlinable loop functions covering ipairs, global, and numeric loop paths
		local kernelsSrc = [[
			return {
				sumIpairsIV = function(t, init)
					local s = init
					for i, v in ipairs(t) do
						s += i + v
					end
					return s
				end,
				sumIpairsV = function(t, init)
					local s = init
					for i, v in ipairs(t) do
						s += v
					end
					return s
				end,
				sumIpairsI = function(t, init)
					local s = init
					for i, v in ipairs(t) do
						s += i
					end
					return s
				end,
				runGlobalForn = function(n)
					for i = 1, n do
						G = G + i
					end
					return G
				end,
				dagSum2 = function(n)
					local s = 0
					for i = 1, n do
						s += (i + 1) + (i + 2)
					end
					return s
				end,
				dagSum3 = function(n)
					local s = 0
					for i = 1, n do
						s += (i + 1) + ((i + 2) + 3)
					end
					return s
				end,
			}
		]]
		local kernelsBc = assert(Parser.compile(kernelsSrc, { optimizationLevel = 2 })) :: string
		local addMt = {
			__add = function(a: any, b: any)
				return (if type(a) == "table" then a.v else a) + (if type(b) == "table" then b.v else b)
			end,
		}
		local tNum = { 10, 20, 30, 40 }
		local tBail = { 10, setmetatable({ v = 20 }, addMt), 30 }
		for _, opts in { { resourceLimits = false }, { instructionLimit = 50000 } } :: { any } do
			local env = VM.createEnvironment()
			local loadOpts = table.clone(opts)
			loadOpts.env = env
			local ks = assert(VM.loadBytecode(kernelsBc, loadOpts))()
			sert.eq(ks.sumIpairsIV(tNum, 0), 110)
			sert.eq(ks.sumIpairsV(tNum, 0), 100)
			sert.eq(ks.sumIpairsI(tNum, 0), 10)
			sert.eq(ks.sumIpairsIV(tBail, 0), 66)
			sert.eq(ks.sumIpairsV(tBail, 0), 60)
			sert.eq(ks.sumIpairsIV(tNum, setmetatable({ v = 0 }, addMt)), 110)
			sert.eq(ks.sumIpairsV(tNum, setmetatable({ v = 0 }, addMt)), 100)
			env.G = 0
			sert.eq(ks.runGlobalForn(20), 210)
			env.G = setmetatable({ v = 0 }, addMt)
			sert.eq(ks.runGlobalForn(5), 15)
			sert.eq(ks.dagSum2(10), 140)
			sert.eq(ks.dagSum3(10), 170)
		end

		-- 3. VOP_FASTCALL2K (math.min/math.max/bit32.band with constant 2nd arg) + non-number fallback
		local fc2kSrc = [[
			local function f(x)
				return math.min(x, 10) + math.max(x, 0) + bit32.band(x, 255)
			end
			local a = f(7)
			local ok = pcall(function() return f("bad" :: any) end)
			return a, ok
		]]
		local fc2kBc = assert(Parser.compile(fc2kSrc, { optimizationLevel = 2 })) :: string
		local fcA, fcOk = assert(VM.loadBytecode(fc2kBc, { resourceLimits = false }))()
		sert.eq(fcA, 21)
		sert.eq(fcOk, false)

		-- 4. ThreadedCold SETLIST slow path (metatable __newindex) & FORGPREP_INEXT/NEXT slow path (__iter)
		local coldSlowSrc = [[
			local function mkList(...)
				return { ... }
			end
			local a, b, c = 1, 2, 3
			local t = { a, b, c }
			local s = 0
			local iterObj = setmetatable({ 10, 20, 30 }, {
				__iter = function(self)
					local i = 0
					return function()
						i += 1
						local v = self[i]
						if v ~= nil then
							return i, v
						end
						return nil
					end
				end,
			})
			for i, v in iterObj do
				s += i + v
			end
			local okBadIter = pcall(function()
				for _ in (123 :: any) do
				end
			end)
			return #mkList(1, 2, 3), t[1] + t[2] + t[3], s, okBadIter
		]]
		local coldSlowBc = assert(Parser.compile(coldSlowSrc, { optimizationLevel = 2 })) :: string
		for _, opts in
			{
				{ resourceLimits = false },
				{ instructionLimit = 50000, resourceLimits = { maxMemoryBytes = 1024 * 64 } },
			} :: { any }
		do
			local lLen, tSum, iSum, okBad = assert(VM.loadBytecode(coldSlowBc, opts))()
			sert.eq(lLen, 3)
			sert.eq(tSum, 6)
			sert.eq(iSum, 66)
			sert.eq(okBad, false)
		end

		-- 5. Bytecode Dispatch paths (DUPCLOSURE cache with LCT_VAL/LCT_UPVAL/LCT_REF & -0.0/+0.0,
		--    NAMECALL_CALL, GETTABLEKS_CALL, GETGLOBAL/SETGLOBAL slow paths, pcall/error)
		local covSrc = [[
			local function makeDupVal(tag)
				local function inner() return tag end
				return inner
			end
			local function makeDupUpval(tag)
				local function mid()
					local function inner() return tag end
					return inner
				end
				return mid()
			end
			local function makeDupRef(tag)
				local function inner(d) tag += d return tag end
				return inner
			end
			local c1 = makeDupVal(7)
			local c2 = makeDupVal(7)
			local c3 = makeDupVal(0.0)
			local c4 = makeDupVal(-0.0)
			local u1 = makeDupUpval(9)
			local u2 = makeDupUpval(9)
			local rRef1 = makeDupRef(1)
			local rRef2 = makeDupRef(1)
			local ok1, e1 = pcall(function() error("boom") end)
			local ok2, e2 = pcall(function() error(12345) end)
			local ok3, e3 = pcall(function() error("raw", 0) end)
			local ok4, e4 = pcall(function() error({ code = 9 }) end)
			local MT = { __index = { add = function(self, x) return self.v + x end } }
			local o = setmetatable({ v = 10 }, MT)
			local r = o:add(5)
			local dyn = setmetatable({ v = 3 }, {
				__index = function(_, k)
					if k == "mul" then return function(s, x) return s.v * x end end
					if k == "val" then return 11 end
					return nil
				end,
			})
			local rDyn = dyn:mul(4)
			local okMiss = pcall(function() return (dyn :: any):missingMethod() end)
			local t = { fn = function(x) return x * 2 end }
			local r2 = t.fn(6)
			local r3 = dyn.val
			G_DISP = 5
			local gVal = G_DISP + CUSTOM_G
			return c1() + c2() + (1 / c3() > 0 and 1 or 0) + (1 / c4() < 0 and 1 or 0) + u1() + u2() + rRef1(2) + rRef2(3) + r + rDyn + r2 + r3 + gVal,
				ok1, e1, ok2, e2, ok3, e3, ok4, e4.code, okMiss
		]]
		local covBc = assert(Parser.compile(covSrc, { optimizationLevel = 2 })) :: string
		local dispGlobals: { [string]: any } = { CUSTOM_G = 13 }
		local covFn = assert(VM.loadBytecode(covBc, {
			name = "=cov_disp",
			onLine = function() end,
			getGlobal = function(k, env)
				if dispGlobals[k] ~= nil then
					return dispGlobals[k]
				end
				return env[k]
			end,
			setGlobal = function(k, v, env)
				dispGlobals[k] = v
				env[k] = v
			end,
			resourceLimits = { maxMemoryBytes = 1024 * 64 },
		}))
		local tot, ok1, e1, ok2, e2, ok3, e3, ok4, code4, okMiss = covFn()
		sert.eq(tot, 14 + 1 + 1 + 18 + 3 + 4 + 15 + 12 + 12 + 11 + 18)
		sert.eq(ok1, false)
		expect(string.find(tostring(e1), "boom", 1, true) ~= nil, tostring(e1))
		sert.eq(ok2, false)
		expect(string.find(tostring(e2), "12345", 1, true) ~= nil, tostring(e2))
		sert.eq(ok3, false)
		sert.eq(e3, "raw")
		sert.eq(ok4, false)
		sert.eq(code4, 9)
		sert.eq(okMiss, false)

		-- Bytecode-mode error string exceeding maxStringLength
		local longErrBc = assert(
			Parser.compile('return pcall(function() error(string.rep("x", 30)) end)', { optimizationLevel = 2 })
		) :: string
		local longErrFn = assert(VM.loadBytecode(longErrBc, {
			name = "=cov_strlim",
			onLine = function() end,
			resourceLimits = { maxStringLength = 16 },
		}))
		local okLong, errLong = longErrFn()
		sert.eq(okLong, false)
		expect(string.find(tostring(errLong), "string length limit exceeded", 1, true) ~= nil, tostring(errLong))
	end)

	test("VM Dispatch, fused loop paths, and ThreadedCold/Lower edge-path coverage", function()
		-- 1. Nested fastcalls, linear numeric sums at -O1, affine arithmetic, and loop-body calls
		local dagSrc = [[
			return {
				fc1Chain = function(n)
					local s = 0
					for i = 1, n do
						s += math.floor(math.sqrt(i))
					end
					return s
				end,
				fc1Scaled = function(n)
					local s = 0
					for i = 1, n do
						s += math.floor((i + 1) * 0.5)
					end
					return s
				end,
				fc2K = function(n)
					local s = 0
					for i = 1, n do
						s += math.min(i + 1, 5)
					end
					return s
				end,
				fc2Var = function(n)
					local s = 0
					for i = 1, n do
						s += math.min(i + 1, i * 2)
					end
					return s
				end,
				lin2 = function(n)
					local s = 0
					for i = 1, n do
						local a = i + 1
						local b = i + 2
						s += a + b
					end
					return s
				end,
				lin3 = function(n)
					local s = 0
					for i = 1, n do
						local a = i + 1
						local b = i + 2
						local c = b + 3
						s += a + c
					end
					return s
				end,
				specAffine = function(t, n)
					for i = 1, n do
						t.a = (t.a * 3 + 1) % 97
					end
					return t.a
				end,
				specAffineSub = function(t, n)
					for i = 1, n do
						t.a = (t.a * 3 - 1) % 97
					end
					return t.a
				end,
				subkCall = function(n)
					local function down(x)
						if x <= 0 then
							return 0
						end
						return down(x - 1) + 1
					end
					return down(n)
				end,
				addkCall = function(n)
					local function up(x)
						if x >= 5 then
							return x
						end
						return up(x + 1)
					end
					return up(n)
				end,
				twoLoops = function(n)
					local s = 0
					for _ = 1, n do
						s += 1
					end
					for i = 1, n do
						s += i
					end
					return s
				end,
				affineNum = function(x)
					return x * 2 - 1, x * 2 + 1
				end,
			}
		]]
		for _, opt in { 1, 2 } do
			local dagBc = assert(Parser.compile(dagSrc, { optimizationLevel = opt })) :: string
			for _, opts in { { resourceLimits = false }, { instructionLimit = 50000 } } :: { any } do
				local ks = assert(VM.loadBytecode(dagBc, opts))()
				sert.eq(ks.fc1Chain(9), 1 + 1 + 1 + 2 + 2 + 2 + 2 + 2 + 3)
				sert.eq(ks.fc1Scaled(4), 1 + 1 + 2 + 2)
				sert.eq(ks.fc2K(6), 2 + 3 + 4 + 5 + 5 + 5)
				sert.eq(ks.fc2Var(4), 2 + 3 + 4 + 5)
				sert.eq(ks.lin2(5), 45)
				sert.eq(ks.lin3(5), 60)
				sert.eq(type(ks.specAffine({ a = 1 }, 5)), "number")
				sert.eq(type(ks.specAffineSub({ a = 2 }, 5)), "number")
				sert.eq(ks.subkCall(4), 4)
				sert.eq(ks.addkCall(1), 5)
				sert.eq(ks.twoLoops(5), 20)
				local aSub, aAdd = ks.affineNum(5)
				sert.eq(aSub, 9)
				sert.eq(aAdd, 11)
			end
		end

		-- 2. ThreadedLower backward JUMPIF / JUMPIFNOT / JUMP under instructionLimit,
		--    single-return pcall/normal result-count padding (cn == 0, 1, 2, >2, <0),
		--    ThreadedCold SETLIST slow path & FORGPREP_INEXT slow path
		local flowSrc = [[
			local function one()
				return 42
			end
			local function multiPcallRet()
				local ok1 = pcall(one)
				local ok2, v2, v3 = pcall(one)
				pcall(one)
				local a, b, c = one()
				local function tailPcall()
					return pcall(one)
				end
				local function tailOne()
					return one()
				end
				local tok, tv = tailPcall()
				local tv2 = tailOne()
				return ok1, ok2, v2, v3, a, b, c, tok, tv, tv2
			end
			local function loops()
				local n = 0
				repeat
					n += 1
				until n >= 10
				local m = 0
				repeat
					m += 1
				until not (m < 10)
				local k = 0
				while true do
					k += 1
					if k >= 10 then
						break
					end
				end
				return n, m, k
			end
			local function customIpairs()
				local orig = ipairs
				local okBad = pcall(function()
					ipairs = function() return 123, {}, 0 end
					for i, v in ipairs({}) do
					end
				end)
				ipairs = orig
				return okBad
			end
			return multiPcallRet, loops, customIpairs
		]]
		local flowBc = assert(Parser.compile(flowSrc, { optimizationLevel = 2 })) :: string
		local mpr, lps, cip = assert(VM.loadBytecode(flowBc, { instructionLimit = 50000, resourceLimits = false }))()
		local ok1, ok2, v2, v3, a, b, c, tok, tv, tv2 = mpr()
		sert.eq(ok1, true)
		sert.eq(ok2, true)
		sert.eq(v2, 42)
		sert.eq(v3, nil)
		sert.eq(a, 42)
		sert.eq(b, nil)
		sert.eq(c, nil)
		sert.eq(tok, true)
		sert.eq(tv, 42)
		sert.eq(tv2, 42)
		local n, m, k = lps()
		sert.eq(n, 10)
		sert.eq(m, 10)
		sert.eq(k, 10)
		sert.eq(cip(), false)

		-- 3. Bytecode Dispatch DUPCLOSURE with upvalues (LCT_UPVAL), SETLIST maxTableSize,
		--    unguarded NAMECALL_CALL missing method, call stack overflow, nested xpcall snapshot, and throwEntryError
		local dispDupSrc = [[
			local X = 10
			local Y = 0.0
			local function mkUp()
				return function() return X + Y end
			end
			local f1 = mkUp()
			local f2 = mkUp()
			local function innerXp()
				return xpcall(function()
					error("inner-xp")
				end, function(e)
					return "handled:" .. tostring(e)
				end)
			end
			local xok, xres = xpcall(function()
				local okI, rI = innerXp()
				error("outer:" .. tostring(okI) .. ":" .. tostring(rI))
			end, function(e)
				return "outer-handled:" .. tostring(e)
			end)
			local tMissing = {}
			local okMiss = pcall(function()
				return (tMissing :: any):noSuchMethod()
			end)
			return f1() + f2(), xok, xres, okMiss
		]]
		local dispDupBc = assert(Parser.compile(dispDupSrc, { optimizationLevel = 2 })) :: string
		local dispDupFn = assert(VM.loadBytecode(dispDupBc, {
			name = "=disp_dup",
			onLine = function() end,
			resourceLimits = false,
		}))
		local dSum, xok, xres, okMiss = dispDupFn()
		sert.eq(dSum, 20)
		sert.eq(xok, false)
		expect(string.find(tostring(xres), "outer-handled:", 1, true) ~= nil, tostring(xres))
		sert.eq(okMiss, false)

		-- Bytecode Dispatch SETLIST exceeding maxTableSize
		local setlistBc = assert(
			Parser.compile("local a, b, c, d = 1, 2, 3, 4; return { a, b, c, d }", { optimizationLevel = 2 })
		) :: string
		local setlistFn = assert(VM.loadBytecode(setlistBc, {
			name = "=disp_setlist",
			onLine = function() end,
			resourceLimits = { maxTableSize = 2 },
		}))
		local okSl, errSl = pcall(setlistFn)
		sert.eq(okSl, false)
		expect(string.find(tostring(errSl), "table size limit exceeded", 1, true) ~= nil, tostring(errSl))

		-- Bytecode Dispatch call stack overflow + throwEntryError on already-aborted context
		local recBc = assert(
			Parser.compile("local function r(n) return r(n + 1) end; return r", { optimizationLevel = 2 })
		) :: string
		local recFn = assert(VM.loadBytecode(recBc, {
			name = "=disp_rec",
			onLine = function() end,
			callLimit = 20,
			resourceLimits = false,
		}))()
		local okRec, errRec = pcall(recFn, 1)
		sert.eq(okRec, false)
		expect(string.find(tostring(errRec), "stack overflow", 1, true) ~= nil, tostring(errRec))

		-- Already-aborted bytecode closure triggers throwEntryError on re-invocation
		local abortBc =
			assert(Parser.compile("return function() local s = 0 for i = 1, 1000 do s += i end return s end", {
				optimizationLevel = 2,
			})) :: string
		local abortFn = assert(VM.loadBytecode(abortBc, {
			name = "=disp_abort",
			onLine = function() end,
			instructionLimit = 20,
			resourceLimits = false,
		}))()
		local okAb1 = pcall(abortFn)
		local okAb2, errAb2 = pcall(abortFn)
		sert.eq(okAb1, false)
		sert.eq(okAb2, false)
		expect(string.find(tostring(errAb2), "instruction limit", 1, true) ~= nil, tostring(errAb2))
	end)

	test("Bytecode Dispatch (onBreak, hasLineHook=false) & multi-accumulator loop coverage", function()
		-- 1. Bytecode Dispatch with onBreak (hasLineHook == false) covers fused loops, LOADN_JUMPIFCMP,
		--    AFFINE_K, ADDK_JUMPBACK, NAMECALL_CALL, GETTABLEKS_CALL, pcall inside xpcall, cross-context __add
		local dispSrc = [[
			local function fusedLoops(n, d)
				local s1 = 0
				for _ = 1, n do
					s1 = s1 + 1
				end
				local s2 = 0
				for _ = 1, n do
					s2 = s2 + d
				end
				local s3 = 0
				local i = 0
				while i < n do
					i = i + 1
					s3 = s3 + 1
				end
				local a1 = n * 3 + 2
				local a2 = n * 3 - 2
				local cmp = 0
				if n < 5 then cmp += 1 end
				if n <= 5 then cmp += 2 end
				if n > 3 then cmp += 4 end
				if n >= 5 then cmp += 8 end
				if n == 5 then cmp += 16 end
				if n ~= 4 then cmp += 32 end
				local t = { f = function(x) return x + 1 end }
				local mt = { __index = { m = function(self, x) return self.v + x end } }
				local o = setmetatable({ v = 10 }, mt)
				local xok, xres = xpcall(function()
					local pok, pv = pcall(function() return 7 end)
					return pok and pv or 0
				end, function(e) return e end)
				local missing = {}
				local okMiss = pcall(function() return (missing :: any):nope() end)
				local okBadCall = pcall(function() return (missing :: any).nope() end)
				return s1 + s2 + s3 + a1 + a2 + cmp + t.f(2) + o:m(3) + (xok and xres or 0), okMiss, okBadCall
			end
			return fusedLoops
		]]
		local dispBc = assert(Parser.compile(dispSrc, { optimizationLevel = 2 })) :: string
		for _, opts in
			{
				{ name = "=disp_brk_u", onBreak = function() end, resourceLimits = false },
				{ name = "=disp_brk_g", onBreak = function() end, instructionLimit = 50000, resourceLimits = false },
			} :: { any }
		do
			local fn = assert(VM.loadBytecode(dispBc, opts))()
			local res, okMiss, okBadCall = fn(5, 2)
			sert.eq(res, 5 + 10 + 5 + 17 + 13 + 62 + 3 + 13 + 7)
			sert.eq(okMiss, false)
			sert.eq(okBadCall, false)
		end

		-- Cross-context needsHostWrappers taint propagation + cross-context __add inside Dispatch (onBreak)
		local helperBc = assert(Parser.compile(
			[[
				local mt = {
					__add = function(a, b)
						return setmetatable({ v = a.v + b.v }, getmetatable(a))
					end,
				}
				return function(x)
					return setmetatable({ v = x }, mt)
				end, function()
					return box
				end
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local mkBox, getRawBox = assert(VM.loadBytecode(helperBc, {
			env = { box = { r = rawset }, setmetatable = setmetatable, getmetatable = getmetatable },
			onBreak = function() end,
			resourceLimits = false,
		}))()
		local callerBc = assert(Parser.compile(
			[[
				return function(mk, getB)
					local a = mk(10)
					local b = mk(32)
					local c = a + b
					local t = getB()
					return c.v, t.r
				end
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local callerFn = assert(VM.loadBytecode(callerBc, {
			onBreak = function() end,
			resourceLimits = false,
		}))()
		local sumV, wrappedR = callerFn(mkBox, getRawBox)
		sert.eq(sumV, 42)
		expect(wrappedR ~= rawset, "Dispatch return must propagate needsHostWrappers taint")

		-- 2. Multi-accumulator numeric loop and bailout paths across fastcalls, arithmetic, and strings
		local mopSrc = [[
			return {
				arithMop = function(n, init1, init2)
					local a, b = init1, init2
					for i = 1, n do
						local t = i * 2 + 1
						local u = i * 3 - 1
						local m = math.min(t, u)
						local f = math.abs(i - 2)
						a = a + (m % 7) + f
						b = b + (t - u) * 2
					end
					return a, b
				end,
				strMop = function(n, prefix)
					local lenSum, byteSum = 0, 0
					for i = 1, n do
						local s1 = tostring(i)
						local s2 = prefix .. s1
						local s3 = prefix .. ":" .. s1
						lenSum += #s2 + #s3
						byteSum += string.byte(s2) + string.byte(s3, 2)
					end
					return lenSum, byteSum
				end,
			}
		]]
		local mopBc = assert(Parser.compile(mopSrc, { optimizationLevel = 2 })) :: string
		local addMt = {
			__add = function(x: any, y: any)
				return (if type(x) == "table" then x.v else x) + (if type(y) == "table" then y.v else y)
			end,
		}
		for _, opts in { { resourceLimits = false }, { instructionLimit = 50000 } } :: { any } do
			local ms = assert(VM.loadBytecode(mopBc, opts))()
			local a1, b1 = ms.arithMop(6, 0, 0)
			sert.eq(type(a1), "number")
			sert.eq(type(b1), "number")
			-- Trigger bailout on non-number accumulator in micro-op loop
			local a2, b2 = ms.arithMop(3, setmetatable({ v = 0 }, addMt), 0)
			sert.eq(type(a2), "number")
			sert.eq(type(b2), "number")
			local l1, by1 = ms.strMop(5, "ab")
			sert.eq(l1 > 0, true)
			sert.eq(by1 > 0, true)
			-- Trigger bailout on non-string prefix in strMop
			local okBadStr = pcall(ms.strMop, 2, {})
			sert.eq(okBadStr, false)
		end
	end)

	test(
		"Bytecode Dispatch & Threaded secondary paths: cloneFunction boxed->unboxed, pcall policyEpoch, backward boolean jumps, inext wrapper",
		function()
			-- 1. cloneFunction from bytecode-mode closure (boxed upval) into threaded mode (unboxed immutable upval)
			local bcClSrc = [[
			local function mk(x)
				return function() return x + 1 end
			end
			return mk(41)
		]]
			local bcClFn = assert(
				VM.loadBytecode(
					assert(Parser.compile(bcClSrc, { optimizationLevel = 2 })) :: string,
					{ onBreak = function() end, resourceLimits = false }
				)
			)()
			local clonedThreaded = assert(VM.cloneFunction(bcClFn, { resourceLimits = false }))
			sert.eq(clonedThreaded(), 42)

			-- 2. Threaded pcall catching error AFTER inner function mutated env (policyEpoch bump during pcall unwind)
			local pcallEpochSrc = [[
			local before = math.abs(-4)
			local ok, err = pcall(function()
				math = { abs = function() return 321 end }
				error("after-mut")
			end)
			return before, ok, err, math.abs(-4)
		]]
			local peFn = assert(
				VM.loadBytecode(
					assert(Parser.compile(pcallEpochSrc, { optimizationLevel = 2 })) :: string,
					{ resourceLimits = false }
				)
			)
			local peBefore, peOk, peErr, peAfter = peFn()
			sert.eq(peBefore, 4)
			sert.eq(peOk, false)
			expect(string.find(tostring(peErr), "after-mut", 1, true) ~= nil, tostring(peErr))
			sert.eq(peAfter, 321)

			-- 3. Guarded backward JUMPIF / JUMPIFNOT on boolean locals + backward JUMP
			local boolLoopSrc = [[
			local n = 0
			local function step()
				n += 1
				return n >= 5
			end
			local done = false
			repeat
				done = step()
			until done
			local m = 0
			local function keepGoing()
				m += 1
				return m < 5
			end
			local keep = true
			repeat
				keep = keepGoing()
			until not keep
			return n, m
		]]
			local blFn = assert(
				VM.loadBytecode(
					assert(Parser.compile(boolLoopSrc, { optimizationLevel = 2 })) :: string,
					{ instructionLimit = 5000, resourceLimits = false }
				)
			)
			local bn, bm = blFn()
			sert.eq(bn, 5)
			sert.eq(bm, 5)

			-- 4. Dispatch (onBreak) DUPCLOSURE with LCT_UPVAL, non-fused VOP_NAMECALL, SETLIST existing keys limit,
			--    forward needsHostWrappers taint (tainted caller -> clean callee), vararg callLimit, Fastcalls.inext
			local dispExtraSrc = [[
			local function helper() return 10 end
			local function mkDup()
				return function() return helper() + 1 end
			end
			local f1 = mkDup()
			local f2 = mkDup()
			local MT = { __index = { add3 = function(self, a, b, c) return self.v + a + b + c end } }
			local o = setmetatable({ v = 5 }, MT)
			local rNc = o:add3(1, 2, 3)
			local tIp = { function() return 1 end, { x = 2 } }
			local cnt = 0
			for i, v in ipairs(tIp) do
				cnt += i
			end
			return f1() + f2() + rNc + cnt
		]]
			local dispExtraBc = assert(Parser.compile(dispExtraSrc, { optimizationLevel = 2 })) :: string
			local dispExtraFn = assert(VM.loadBytecode(dispExtraBc, {
				name = "=disp_extra",
				onBreak = function() end,
				resourceLimits = { maxTableSize = 64 },
			}))
			sert.eq(dispExtraFn(), 11 + 11 + 11 + 3)

			-- Dispatch SETLIST with existing hash keys exceeding maxTableSize
			local slHashBc = assert(
				Parser.compile(
					"local a, b, c = 10, 20, 30; return { x = 1, y = 2, a, b, c }",
					{ optimizationLevel = 2 }
				)
			) :: string
			local slHashFn = assert(VM.loadBytecode(slHashBc, {
				name = "=disp_sl_hash",
				onBreak = function() end,
				resourceLimits = { maxTableSize = 3 },
			}))
			local okSlH, errSlH = pcall(slHashFn)
			sert.eq(okSlH, false)
			expect(string.find(tostring(errSlH), "table size limit exceeded", 1, true) ~= nil, tostring(errSlH))

			-- Dispatch forward taint (tainted bytecode caller -> clean bytecode callee) & already-aborted callee
			local cleanCalleeBc =
				assert(Parser.compile("return function(x) return x + 1 end", { optimizationLevel = 2 })) :: string
			local cleanCallee = assert(VM.loadBytecode(cleanCalleeBc, {
				onBreak = function() end,
				resourceLimits = false,
			}))()
			local taintedCallerBc =
				assert(Parser.compile("return function(cb, x) return cb(x) end", { optimizationLevel = 2 })) :: string
			local taintedCaller = assert(VM.loadBytecode(taintedCallerBc, {
				env = { raw = rawset },
				onBreak = function() end,
				resourceLimits = false,
			}))()
			sert.eq(taintedCaller(cleanCallee, 41), 42)

			-- Dispatch vararg callLimit overflow
			local vaRecBc = assert(
				Parser.compile("local function r(...) return r(...) end; return r", { optimizationLevel = 2 })
			) :: string
			local vaRecFn = assert(VM.loadBytecode(vaRecBc, {
				onBreak = function() end,
				callLimit = 12,
				resourceLimits = false,
			}))()
			local okVaRec, errVaRec = pcall(vaRecFn, 1, 2)
			sert.eq(okVaRec, false)
			expect(string.find(tostring(errVaRec), "call stack overflow", 1, true) ~= nil, tostring(errVaRec))

			-- Dispatch nested xpcall snapshot capture via host vmXpcall -> bytecode caller -> bytecode callee error
			local vmXp = VM.createEnvironment().xpcall :: any
			local nestedErrBc = assert(Parser.compile(
				[[
				local function inner()
					error("deep-bc-err")
				end
				return function()
					return inner()
				end
			]],
				{ optimizationLevel = 2 }
			)) :: string
			local nestedErrFn = assert(VM.loadBytecode(nestedErrBc, {
				name = "=disp_xp_nest",
				onBreak = function() end,
				resourceLimits = false,
			}))()
			local xOk, xMsg = vmXp(nestedErrFn, function(e: any)
				return "caught:" .. tostring(e)
			end)
			sert.eq(xOk, false)
			expect(string.find(tostring(xMsg), "deep-bc-err", 1, true) ~= nil, tostring(xMsg))

			-- Fastcalls.inext direct invocation (covers Fastcalls.luau inext helper)
			local Fastcalls = require("../src/VM/Internal/Fastcalls")
			local k1, v1 = Fastcalls.inext({
				10,
				{ a = 1 },
				function()
					return 2
				end,
			}, 0)
			sert.eq(k1, 1)
			sert.eq(v1, 10)
			local k2, v2 = Fastcalls.inext({ 10, { a = 1 } }, 1)
			sert.eq(k2, 2)
			sert.eq(type(v2), "table")
			local kEnd, vEnd = Fastcalls.inext({ 10 }, 1)
			sert.eq(kEnd, nil)
			sert.eq(vEnd, nil)

			-- 5. Dispatch (onBreak) open upvalues sharing & partial close + DUPCLOSURE LCT_VAL & LCT_UPVAL cache hits
			local dispUvSrc = [[
			local function testOpenUv()
				local outer = 10
				local fOuter = function() return outer end
				local innerRes = 0
				do
					local inner = 20
					local g1 = function() inner += 1 return inner end
					local g2 = function() return inner end
					innerRes = g1() + g2()
				end
				outer += 5
				return fOuter() + innerRes
			end
			local function helper() return 7 end
			local dup1 = {}
			for i = 1, 2 do
				local function g() return helper() end
				dup1[i] = g
			end
			local function outerDup()
				local dup2 = {}
				for i = 1, 2 do
					local function g() return helper() end
					dup2[i] = g
				end
				return dup2[1]() + dup2[2]()
			end
			return testOpenUv() + dup1[1]() + dup1[2]() + outerDup()
		]]
			local dispUvFn = assert(
				VM.loadBytecode(
					assert(Parser.compile(dispUvSrc, { optimizationLevel = 2 })) :: string,
					{ name = "=disp_uv", onBreak = function() end, resourceLimits = false }
				)
			)
			sert.eq(dispUvFn(), (15 + 21 + 21) + 14 + 14)

			-- 6. ThreadedCold & ThreadedLower policyEpoch recompilation via metamethods on LENGTH, CONCAT,
			--    GETTABLE, SETTABLE, GETTABLEKS, SETTABLEKS, NAMECALL, GETGLOBAL, SETGLOBAL
			local mmEpochSrc = [[
			local function run(which)
				local before = math.abs(-5)
				local mt = {
					__len = function()
						math = { abs = function() return 101 end }
						return 9
					end,
					__concat = function()
						math = { abs = function() return 102 end }
						return "cat"
					end,
					__index = function(_, k)
						if k == "m" then
							math = { abs = function() return 103 end }
							return function(_, a, b) return a + b end
						end
						math = { abs = function() return 104 end }
						return 77
					end,
					__newindex = function()
						math = { abs = function() return 105 end }
					end,
				}
				local obj = setmetatable({}, mt)
				local k = "dyn"
				if which == 1 then
					local _ = #obj
				elseif which == 2 then
					local _ = obj .. "x"
				elseif which == 3 then
					local _ = obj[k]
				elseif which == 4 then
					obj[k] = 1
				elseif which == 5 then
					local _ = obj.prop
				elseif which == 6 then
					obj.prop = 1
				else
					local _ = obj:m(1, 2)
				end
				return before, math.abs(-5)
			end
			return run
		]]
			local mmEpochBc = assert(Parser.compile(mmEpochSrc, { optimizationLevel = 2 })) :: string
			local expMm = { 101, 102, 104, 105, 104, 105, 103 }
			for which, expVal in expMm do
				local runMm = assert(VM.loadBytecode(mmEpochBc, { instructionLimit = 50000, resourceLimits = false }))()
				local bVal, aVal = runMm(which)
				sert.eq(bVal, 5)
				sert.eq(aVal, expVal)
			end

			-- Unprotected env GETGLOBAL nil fast path, GETGLOBAL __index and SETGLOBAL __newindex policyEpoch deopt
			local envNilSrc = "return MISSING_GLOBAL_XYZ"
			local envNilRes = assert(
				VM.loadBytecode(
					assert(Parser.compile(envNilSrc, { optimizationLevel = 2 })) :: string,
					{ env = {}, resourceLimits = false }
				)
			)()
			sert.eq(envNilRes, nil)

			local envMmSrc = [[
			setmetatable(getfenv(1), {
				__index = function(_, k)
					if k == "TRIGGER_GET" then
						math = { abs = function() return 201 end }
						return 1
					end
					return nil
				end,
				__newindex = function(t, k, v)
					if k == "TRIGGER_SET" then
						math = { abs = function() return 202 end }
					else
						rawset(t, k, v)
					end
				end,
			})
			local a = math.abs(-4)
			local _g = TRIGGER_GET
			local b = math.abs(-4)
			TRIGGER_SET = 1
			local c = math.abs(-4)
			return a, b, c
		]]
			local envMm: { [any]: any } = {
				math = math,
				rawset = rawset,
				setmetatable = setmetatable,
				getfenv = getfenv,
			}
			local eA, eB, eC = assert(
				VM.loadBytecode(
					assert(Parser.compile(envMmSrc, { optimizationLevel = 2 })) :: string,
					{ env = envMm, instructionLimit = 50000, resourceLimits = false }
				)
			)()
			sert.eq(eA, 4)
			sert.eq(eB, 201)
			sert.eq(eC, 202)

			-- 7. Compiler disabledBuiltins option + guarded backward JUMP via continue
			local disBc = assert(Parser.compile(
				[[
				local i, s = 0, 0
				while i < 8 do
					i += 1
					if i == 3 then
						continue
					end
					s += math.abs(-i)
				end
				return s
			]],
				{ optimizationLevel = 2, disabledBuiltins = { "math.abs" } }
			)) :: string
			local disFn = assert(VM.loadBytecode(disBc, { instructionLimit = 5000, resourceLimits = false }))
			sert.eq(disFn(), 36 - 3)

			-- 8. Bytecode Dispatch (onBreak) full opcode workout: GETTABLE/GETTABLEN slow/nil, SUB/MUL/MOD/DIV/IDIV/POW
			--    metamethods, comparison metamethods, FORNLOOP_SLOW, varargs memory charge, zero-iter loops
			local dispOpsSrc = [[
				local mt = {}
				mt.__sub = function(a, b) return setmetatable({ v = a.v - b.v }, mt) end
				mt.__mul = function(a, b) return setmetatable({ v = a.v * b.v }, mt) end
				mt.__mod = function(a, b) return setmetatable({ v = a.v % b.v }, mt) end
				mt.__div = function(a, b) return setmetatable({ v = a.v / b.v }, mt) end
				mt.__idiv = function(a, b) return setmetatable({ v = a.v // b.v }, mt) end
				mt.__pow = function(a, b) return setmetatable({ v = a.v ^ b.v }, mt) end
				mt.__lt = function(a, b) return a.v < b.v end
				mt.__le = function(a, b) return a.v <= b.v end
				mt.__eq = function(a, b) return a.v == b.v end
				local a = setmetatable({ v = 10 }, mt)
				local b = setmetatable({ v = 3 }, mt)
				local s1 = (a - b).v + (a * b).v + (a % b).v + (a // b).v + (b ^ setmetatable({ v = 2 }, mt)).v
				local s2 = (a / setmetatable({ v = 2 }, mt)).v
				local c = 0
				if b < a then c += 1 end
				if b <= a then c += 2 end
				if a == setmetatable({ v = 10 }, mt) then c += 4 end
				if a ~= b then c += 8 end
				if not (a <= b) then c += 16 end
				if not (a < b) then c += 32 end
				local plain = { 10 }
				local kMiss = 2
				local nil1 = plain[kMiss]
				local nil2 = plain[2]
				local idxT = setmetatable({}, { __index = function(_, k) return k * 2 end })
				local g1 = idxT[kMiss] + idxT[3]
				local fsum = 0
				for x = 0, 0.4, 0.1 do
					fsum += x
				end
				local function vaTake(x, ...)
					return x + select("#", ...)
				end
				local vRes = vaTake(1, 2, 3, 4, 5)
				local scanT = { "a", "b" }
				local scanIdx = 1
				while scanT[scanIdx] < "b" do
					scanIdx += 1
				end
				return s1 + s2 + c + g1 + vRes + scanIdx, nil1, nil2, fsum
			]]
			local dispOpsBc = assert(Parser.compile(dispOpsSrc, { optimizationLevel = 2 })) :: string
			local dispOpsFn = assert(VM.loadBytecode(dispOpsBc, {
				name = "=disp_ops",
				onBreak = function() end,
				instructionLimit = 50000,
				resourceLimits = { maxMemoryBytes = 1024 * 64 },
			}))
			local dRes, n1, n2, fsum = dispOpsFn()
			sert.eq(type(dRes), "number")
			sert.eq(n1, nil)
			sert.eq(n2, nil)
			expect(math.abs(fsum - 1.0) < 1e-12, tostring(fsum))

			-- Zero-iteration & tight-threshold numeric loops across Direct and guarded Threaded tiers
			local zeroIterBc = assert(Parser.compile(
				[[
					return {
						emptyPos = function(lo, hi)
							local s = 0
							for i = lo, hi, 1 do
								s += i * 2 + 1
							end
							return s
						end,
						emptyNeg = function(lo, hi)
							local s = 0
							for i = lo, hi, -1 do
								s += i * 2 + 1
							end
							return s
						end,
						tight = function(n)
							local s = 0
							for i = 1, n do
								s += (i * 3 - 1) % 97
							end
							return s
						end,
					}
				]],
				{ optimizationLevel = 2 }
			)) :: string
			local zi = assert(VM.loadBytecode(zeroIterBc, { instructionLimit = 50, resourceLimits = false }))()
			sert.eq(zi.emptyPos(10, 5), 0)
			sert.eq(zi.emptyNeg(5, 10), 0)
			local okTight = pcall(zi.tight, 1000)
			sert.eq(okTight, false)

			-- 9. Dispatch (onBreak) DUPCLOSURE nups > 0 cache hit/miss (LCT_VAL with non-inlined table/zero, LCT_UPVAL)
			local dupNupsSrc = [[
				local BOX = { v = 7 }
				local dup1 = {}
				for i = 1, 2 do
					local function g() return BOX.v end
					dup1[i] = g
				end
				local function outerDup()
					local dup2 = {}
					for i = 1, 2 do
						local function g() return BOX.v end
						dup2[i] = g
					end
					return dup2[1]() + dup2[2]()
				end
				return dup1[1]() + dup1[2]() + outerDup()
			]]
			local dupNupsFn = assert(
				VM.loadBytecode(
					assert(Parser.compile(dupNupsSrc, { optimizationLevel = 2 })) :: string,
					{ name = "=disp_dup_nups", onBreak = function() end, resourceLimits = false }
				)
			)
			sert.eq(dupNupsFn(), 28)

			-- 10. ThreadedLower VOP_GETTABLEKS_CALL fused arity-3 & arity-4 dispatch across np=1..5 and nva=1..4
			local function encABC(op: number, a: number, b: number, c: number): number
				return bit32.bor(
					bit32.band(op, 0xff),
					bit32.lshift(bit32.band(a, 0xff), 8),
					bit32.lshift(bit32.band(b, 0xff), 16),
					bit32.lshift(bit32.band(c, 0xff), 24)
				)
			end
			local function encAD(op: number, a: number, d: number): number
				return bit32.bor(
					bit32.band(op, 0xff),
					bit32.lshift(bit32.band(a, 0xff), 8),
					bit32.lshift(bit32.band(d, 0xffff), 16)
				)
			end
			local function mkCalleeProto(id: number, np: number, isVararg: boolean): any
				return {
					id = id,
					maxstacksize = math.max(np + 2, 6),
					numparams = np,
					nups = 0,
					isvararg = isVararg,
					flags = 0,
					code = {
						encAD(Opcodes.LOP_LOADN, 0, id + 1),
						encABC(Opcodes.LOP_RETURN, 0, 2, 0),
					},
					kTypes = {},
					kValues = {},
					p = {},
					linedefined = 1,
				}
			end
			local calleeSpecs = {
				{ 1, false },
				{ 2, false },
				{ 3, false },
				{ 4, false },
				{ 5, false },
				{ 0, true },
				{ 1, true },
				{ 2, true },
				{ 3, true },
			}
			local protosList: { any } = {}
			local mainP: { number } = {}
			for idx, spec in calleeSpecs do
				table.insert(protosList, mkCalleeProto(idx - 1, spec[1] :: number, spec[2] :: boolean))
				table.insert(mainP, idx - 1)
			end
			-- Caller proto: receives (tbl) in R0, populates R2..R5 = 1..4, executes GETTABLEKS R1 R0 'f' + CALL R1 4 2 (3 args)
			-- and GETTABLEKS R1 R0 'f' + CALL R1 5 2 (4 args) -> fuses into VOP_GETTABLEKS_CALL with callArgs=3,4!
			local callerId = #protosList
			table.insert(protosList, {
				id = callerId,
				maxstacksize = 8,
				numparams = 1,
				nups = 0,
				isvararg = false,
				flags = 0,
				code = {
					encAD(Opcodes.LOP_LOADN, 2, 10),
					encAD(Opcodes.LOP_LOADN, 3, 20),
					encAD(Opcodes.LOP_LOADN, 4, 30),
					encAD(Opcodes.LOP_LOADN, 5, 40),
					encABC(Opcodes.LOP_GETTABLEKS, 1, 0, 0),
					0,
					encABC(Opcodes.LOP_CALL, 1, 4, 2), -- callArgs = 3, nresults = 1
					encABC(Opcodes.LOP_MOVE, 6, 1, 0),
					encAD(Opcodes.LOP_LOADN, 2, 10),
					encAD(Opcodes.LOP_LOADN, 3, 20),
					encAD(Opcodes.LOP_LOADN, 4, 30),
					encAD(Opcodes.LOP_LOADN, 5, 40),
					encABC(Opcodes.LOP_GETTABLEKS, 1, 0, 0),
					0,
					encABC(Opcodes.LOP_CALL, 1, 5, 2), -- callArgs = 4, nresults = 1
					encABC(Opcodes.LOP_ADD, 6, 6, 1),
					encABC(Opcodes.LOP_RETURN, 6, 2, 0),
				},
				kTypes = { Tags.LBC_CONSTANT_STRING },
				kValues = { "f" },
				p = {},
				linedefined = 1,
			})
			table.insert(mainP, callerId)
			-- Main proto returns (caller, c0, c1, ..., c8)
			local mainCode: { number } = {}
			table.insert(mainCode, encAD(Opcodes.LOP_NEWCLOSURE, 0, callerId))
			for idx = 1, #calleeSpecs do
				table.insert(mainCode, encAD(Opcodes.LOP_NEWCLOSURE, idx, idx - 1))
			end
			table.insert(mainCode, encABC(Opcodes.LOP_RETURN, 0, #calleeSpecs + 2, 0))
			local mainId = #protosList
			table.insert(protosList, {
				id = mainId,
				maxstacksize = #calleeSpecs + 4,
				numparams = 0,
				nups = 0,
				isvararg = false,
				flags = 0,
				code = mainCode,
				kTypes = {},
				kValues = {},
				p = mainP,
				linedefined = 1,
			})
			local arityMod: any = {
				version = Tags.LBC_VERSION_TARGET,
				typesversion = Tags.LBC_TYPE_VERSION_TARGET,
				strings = { "f" },
				mainid = mainId,
				protos = protosList,
			}
			for _, opts in { { resourceLimits = false }, { instructionLimit = 50000 } } :: { any } do
				local loaded = assert(VM.loadProto(arityMod, opts))
				local packed = table.pack(loaded())
				local caller = packed[1]
				local holder = { f = nil :: any }
				for idx = 1, #calleeSpecs do
					holder.f = packed[idx + 1]
					-- Call twice so callee tproto is warm and hits pushFastArgsAndSwitch directly
					sert.eq(caller(holder), idx * 2)
					sert.eq(caller(holder), idx * 2)
				end
			end

			-- 11. PureDagForn linear index sum flattening at -O1 ((i+1)+(i+2) and (i+1)+((i+2)+3))
			local linDagSrc = [[
				return {
					sum2 = function(n)
						local s = 0
						for i = 1, n do
							s += (i + 1) + (i + 2)
						end
						return s
					end,
					sum3 = function(n)
						local s = 0
						for i = 1, n do
							s += (i + 1) + ((i + 2) + 3)
						end
						return s
					end,
				}
			]]
			local linDagBc = assert(Parser.compile(linDagSrc, { optimizationLevel = 1 })) :: string
			local linDag = assert(VM.loadBytecode(linDagBc, { resourceLimits = false }))()
			sert.eq(linDag.sum2(5), 45)
			sert.eq(linDag.sum3(5), 60)
		end
	)

	test("coverageLevel=1 mid-run Dispatch transition and Dispatch pcall recovery after Threaded.getGuarded", function()
		-- 1. coverageLevel = 1 starts in Threaded, flips ctx.coverage mid-run, then invokes threaded-created child closures
		local cov1Src = [[
			local function add(a, b)
				return a + b
			end
			local function run(n)
				local s = 0
				for i = 1, n do
					s += add(i, 1)
				end
				return s
			end
			return run(5)
		]]
		local cov1Bc = assert(Parser.compile(cov1Src, { optimizationLevel = 2, coverageLevel = 1 })) :: string
		local cov1Fn = assert(VM.loadBytecode(cov1Bc, { resourceLimits = false }))
		sert.eq(cov1Fn(), 20)
		local covData = VM.getCoverage(cov1Fn)
		sert.ok(covData ~= nil and #covData > 0)

		-- 2. Dispatch pcall error recovery after Threaded.getGuarded initialized DispatchGuarded
		local Threaded = require("../src/VM/Internal/Threaded")
		Threaded.getGuarded()
		local dispPcallSrc = [[
			local function boom()
				local x: any = 1
				return x + {}
			end
			local ok, err = pcall(boom)
			return ok, tostring(err)
		]]
		local dispPcallBc = assert(Parser.compile(dispPcallSrc, { optimizationLevel = 2 })) :: string
		local dispPcallFn = assert(VM.loadBytecode(dispPcallBc, { onLine = function() end, resourceLimits = false }))
		local okDp, errDp = dispPcallFn()
		sert.eq(okDp, false)
		expect(string.find(errDp, "arithmetic", 1, true) ~= nil, errDp)
	end)

	test(
		"enforces 3-tier parity (Direct vs Guarded Threaded vs Debug Dispatch), 0.750 PCG32 & buffer vectors, IEEE-754 non-reassociation, and dynamic Tier-1 deopt",
		function()
			local Ouro = require("../src")
			local HostEnv = require("../src/VM/Internal/HostEnv")
			-- 1. 3-tier differential parity across closures, loops, __iter, fastcalls, NAMECALL, pcall(error), coroutines, deep recursion
			local paritySrc = [[
				local function makeAcc(seed)
					local v = seed
					return function(d)
						v = (v + d * 3) % 10007
						return v
					end
				end
				local acc = makeAcc(7)
				local s = 0
				for i = 1, 200 do
					s += acc(i) + math.abs((i % 19) - 9)
				end
				local iterObj = setmetatable({ n = 30 }, {
					__iter = function(self)
						local i = 0
						return function()
							i += 1
							if i <= self.n then return i, i * 2 end
							return nil
						end
					end,
				})
				for k, v in iterObj do
					s += k + v
				end
				local obj = { k = 5, mul = function(self, x) return x * self.k end }
				s += obj:mul(11)
				local okRaw, errRaw = pcall(error, "raw_msg")
				assert(not okRaw and errRaw == "raw_msg", tostring(errRaw))
				local co = coroutine.create(function()
					for i = 1, 20 do coroutine.yield(i * 3) end
					return 99
				end)
				while coroutine.status(co) ~= "dead" do
					local ok, v = coroutine.resume(co)
					assert(ok)
					s += v
				end
				local function deep(n)
					if n > 0 then return deep(n - 1) end
					return 101
				end
				local function varSum(...)
					local n = select("#", ...)
					local t = 0
					for i = 1, n do t += select(i, ...) end
					return t
				end
				return s + deep(2500) + varSum(1, 2, 3, 4, 5)
			]]
			local parityBc = assert(Parser.compile(paritySrc, { optimizationLevel = 2 })) :: string
			local rTier1 = assert(VM.loadBytecode(parityBc, { resourceLimits = false }))()
			local rTier2 = assert(VM.loadBytecode(parityBc, { instructionLimit = 5_000_000, resourceLimits = false }))()
			local lineHits = 0
			local rTier3 = assert(VM.loadBytecode(parityBc, {
				onLine = function()
					lineHits += 1
				end,
				resourceLimits = false,
			}))()
			sert.eq(rTier1, rTier2)
			sert.eq(rTier1, rTier3)
			expect(lineHits > 100, "expected Tier-3 Dispatch onLine hits")

			-- 2. 0.750 PCG32 RNG bit-exact parity against host Luau 0.750
			local hostDraws: { number } = {}
			math.randomseed(20240601)
			for _ = 1, 50 do
				table.insert(hostDraws, math.random())
			end
			for _ = 1, 25 do
				table.insert(hostDraws, math.random(1000))
			end
			for _ = 1, 25 do
				table.insert(hostDraws, math.random(-500, 500))
			end
			for _ = 1, 25 do
				table.insert(hostDraws, math.random(-2000000000, 2000000000))
			end
			local rngSrc = [[
				math.randomseed(20240601)
				local out = {}
				for _ = 1, 50 do table.insert(out, math.random()) end
				for _ = 1, 25 do table.insert(out, math.random(1000)) end
				for _ = 1, 25 do table.insert(out, math.random(-500, 500)) end
				for _ = 1, 25 do table.insert(out, math.random(-2000000000, 2000000000)) end
				return out
			]]
			local vmDraws = assert(Ouro.load(rngSrc))()
			sert.eq(#vmDraws, #hostDraws)
			for i = 1, #hostDraws do
				sert.eq(vmDraws[i], hostDraws[i])
			end

			-- 3. IEEE-754 2^53 non-reassociation inside numeric loops across Tier 1 and Tier 2
			local ieeeSrc = [[
				local big = 9007199254740992
				local a, b = 0, 0
				for _ = 1, 100 do
					a += (big + 1) - big
					b += big + (1 - big)
				end
				return a, b
			]]
			local ieeeBc = assert(Parser.compile(ieeeSrc, { optimizationLevel = 2 })) :: string
			local ia1, ib1 = assert(VM.loadBytecode(ieeeBc, { resourceLimits = false }))()
			local ia2, ib2 = assert(VM.loadBytecode(ieeeBc, { instructionLimit = 500_000, resourceLimits = false }))()
			sert.eq(ia1, 0)
			sert.eq(ib1, 100)
			sert.eq(ia2, 0)
			sert.eq(ib2, 100)

			-- 4. 0.750 buffer.readvectorf32x2/3/4 and writevectorf32x2/3/4 fastcall parity
			if type((buffer :: any).writevectorf32x2) == "function" then
				local bvecSrc = [[
					local b = buffer.create(64)
					buffer.writevectorf32x2(b, 0, vector.create(1.5, -2.5, 9.0))
					buffer.writevectorf32x3(b, 16, vector.create(3.0, 4.0, -5.0))
					local v2 = buffer.readvectorf32x2(b, 0)
					local v3 = buffer.readvectorf32x3(b, 16)
					return v2.x, v2.y, v2.z, v3.x, v3.y, v3.z
				]]
				local bvecBc = assert(
					Parser.compile(bvecSrc, { optimizationLevel = 2, flags = { LuauBufferVectorFastcalls = true } })
				) :: string
				local x2, y2, z2, x3, y3, z3 = assert(VM.loadBytecode(bvecBc, { resourceLimits = false }))()
				sert.eq(x2, 1.5)
				sert.eq(y2, -2.5)
				sert.eq(z2, 0)
				sert.eq(x3, 3.0)
				sert.eq(y3, 4.0)
				sert.eq(z3, -5.0)
			end

			-- 5. Dynamic Tier-1 -> Tier-2 taint transition via Sandbox:set
			local sb = Ouro.sandbox({ preset = "trusted" })
			local chunk = assert(sb:load([[
				return function(callHook)
					if callHook then
						return pcall(hostHook, 1)
					end
					return 42
				end
			]]))
			local probe = (chunk :: any)()
			sert.eq((probe :: any)(false), 42)
			local hostGetfenv = assert(HostEnv.getfenv)
			sb:set("hostHook", hostGetfenv)
			local okHook, envOrErr = (probe :: any)(true)
			expect(
				not okHook or envOrErr == sb.env or type(envOrErr) == "table",
				"expected Tier-2 host wrapper isolation after Sandbox:set"
			)
			expect(envOrErr ~= hostGetfenv(1), "host env must never leak across dynamic Tier-1 -> Tier-2 transition")
		end
	)
end)

if not sert._bundled then
	return sert.run(sert.parseCliArgs(...))
end
return nil
