--!strict
-- Direct unit tests for the RuntimeEnv hub (environment creation, sandboxing, hidden keys, validation, and wrappers).

local Parser = require("../")
local Ouro = Parser
local BytecodeBuilder = require("../src/Internal/BytecodeBuilder")
local BytecodeDefs = require("../src/Internal/BytecodeDefs")
local RuntimeEnv = require("../src/VM/Internal/RuntimeEnv")
local VM = require("../src/VM")
local sert = require("@sert") :: any
local Opcodes = BytecodeDefs.Opcodes

local describe = sert.describe
local test = sert.test
local expect = sert

describe("RuntimeEnv", function()
	test("creates isolated and read-only environments with tracked-env lookup", function()
		local env = RuntimeEnv.createEnvironment({ globals = { custom = 42 }, libraries = { "base", "math" } })
		sert.eq(env.custom, 42)
		sert.eq(type(env.math), "table")
		sert.eq(env.string, nil)
		sert.eq(RuntimeEnv.isTrackedEnv(env), false)

		local ro = RuntimeEnv.createEnvironment({ globals = { k = 7 }, libraries = { "base" }, readOnly = true })
		sert.eq(table.isfrozen(ro), true)
		sert.eq(ro.k, 7)

		local forked = RuntimeEnv.sandbox(ro, { extra = 99 })
		sert.eq(forked.k, 7)
		sert.eq(forked.extra, 99)
		forked.mutated = 1
		sert.eq(ro.mutated, nil)
	end)

	test("hides and unhides inherited keys cleanly across sandbox overlays", function()
		local base = RuntimeEnv.createEnvironment({
			globals = { shared = "visible" },
			libraries = { "base", "math" },
			readOnly = true,
		})
		local child = RuntimeEnv.sandbox(base)
		sert.eq(child.shared, "visible")
		RuntimeEnv.hideEnvKey(child, "shared")
		sert.eq(child.shared, nil)
		RuntimeEnv.unhideEnvKey(child, "shared")
		sert.eq(child.shared, "visible")

		local roClone = RuntimeEnv.cloneReadOnlyEnv(base, { added = 1 }, { shared = true })
		sert.eq(roClone.added, 1)
		sert.eq(roClone.shared, nil)
	end)

	test("validates compile/load options with close-match suggestions and tracks internal metatables", function()
		local okComp, errComp = pcall(RuntimeEnv.validateCompileOptions, { optimizatonLevel = 2 }, 0)
		sert.eq(okComp, false)
		expect(string.find(tostring(errComp), "did you mean 'optimizationLevel'?", 1, true) ~= nil, tostring(errComp))

		local okLoad, errLoad = pcall(RuntimeEnv.validateLoadOptions, { callLmit = 10 }, 0)
		sert.eq(okLoad, false)
		expect(string.find(tostring(errLoad), "did you mean 'callLimit'?", 1, true) ~= nil, tostring(errLoad))

		local locked = {}
		local realMt = {
			__metatable = "locked",
			__add = function()
				return 1
			end,
		}
		setmetatable(locked, realMt)
		RuntimeEnv.recordLockedMetatable(locked, realMt)
		sert.eq(RuntimeEnv.getInternalMetatable(locked), realMt)
		RuntimeEnv.recordLockedMetatable(locked, nil)
	end)

	test(
		"exercises DirectBlocks call/branch/pair fusions and Direct arity, FORGPREP_NEXT, and chain-boundary handlers",
		function()
			local covSrc = [[
			local sink = 0
			-- 1. Arity 0..5 void (fixedRetKind == 0), 1-return, 2-return, 3/4-return, and vararg 0/1/2-return
			local function v0() sink += 1 end
			local function v1(a) sink += a end
			local function v2(a, b) sink += a + b end
			local function v3(a, b, c) sink += a + b + c end
			local function v4(a, b, c, d) sink += a + b + c + d end
			local function v5(a, b, c, d, e) sink += a + b + c + d + e end
			local function r0() return 1 end
			local function r1(a) return a + 1 end
			local function r2(a, b) return a + b end
			local function r3(a, b, c) return a + b + c end
			local function r4(a, b, c, d) return a + b + c + d end
			local function r5(a, b, c, d, e) return a + b + c + d + e end
			local function ret2(a, b) return a + 1, b + 2 end
			local function ret3(a) return a, a + 1, a + 2 end
			local function ret4(a) return a, a + 1, a + 2, a + 3 end
			local function va0(a, ...) sink += a + select("#", ...) end
			local function va1(a, ...) return a + select("#", ...) end
			local function va2(a, ...) return a, select("#", ...) end

			v0(); v1(1); v2(1, 2); v3(1, 2, 3); v4(1, 2, 3, 4); v5(1, 2, 3, 4, 5)
			sink += r0() + r1(1) + r2(1, 2) + r3(1, 2, 3) + r4(1, 2, 3, 4) + r5(1, 2, 3, 4, 5)
			local t2a, t2b = ret2(3, 4); sink += t2a + t2b
			local t3a, t3b, t3c = ret3(2); sink += t3a + t3b + t3c
			local t4a, t4b, t4c, t4d = ret4(1); sink += t4a + t4b + t4c + t4d
			va0(1, 2, 3); sink += va1(2, 3, 4)
			local v2a, v2b = va2(3, 4, 5); sink += v2a + v2b

			-- 2. DirectBlocks NAMECALL+CALL (nargs=1..4, nrets=0 and 1, missing method)
			local obj = {
				base = 1,
				m0 = function(self) self.base += 1; return self.base, 1 end,
				m1 = function(self, a) self.base += a; return self.base, a end,
				m2 = function(self, a, b) self.base += a + b; return self.base, a + b end,
				m3 = function(self, a, b, c) self.base += a + b + c; return self.base, a + b + c end,
			}
			for _ = 1, 2 do
				obj:m0(); obj:m1(1); obj:m2(1, 2); obj:m3(1, 2, 3)
				local r0a, r0b = obj:m0()
				local r1a, r1b = obj:m1(2)
				local r2a, r2b = obj:m2(2, 3)
				sink += obj:m0() + obj:m1(2) + obj:m2(2, 3) + obj:m3(2, 3, 4) + r0a + r0b + r1a + r1b + r2a + r2b
			end
			local okMiss = pcall(function() return ({}):noSuchMethod() end)
			assert(not okMiss)
			local okMiss1 = pcall(function() return ({}):noSuchMethod(1) end)
			assert(not okMiss1)
			local okMiss2 = pcall(function() return ({}):noSuchMethod(1, 2) end)
			assert(not okMiss2)
			local okMiss3 = pcall(function() return ({}):noSuchMethod(1, 2, 3) end)
			assert(not okMiss3)
			local okMissV0 = pcall(function() ({}):noSuchMethod() end)
			assert(not okMissV0)
			local okMissV1 = pcall(function() ({}):noSuchMethod(1) end)
			assert(not okMissV1)
			local okMissV2 = pcall(function() ({}):noSuchMethod(1, 2) end)
			assert(not okMissV2)
			local okMissV3 = pcall(function() ({}):noSuchMethod(1, 2, 3) end)
			assert(not okMissV3)
			local okMissR0 = pcall(function() local a, b = ({}):noSuchMethod(); return a, b end)
			assert(not okMissR0)
			local okMissR1 = pcall(function() local a, b = ({}):noSuchMethod(1); return a, b end)
			assert(not okMissR1)
			local okMissR2 = pcall(function() local a, b = ({}):noSuchMethod(1, 2); return a, b end)
			assert(not okMissR2)

			-- 3. DirectBlocks GETIMPORT+CALL (nargs=0..4, nrets=0,1,2)
			local function testImports()
				os.clock(); tostring(1); math.atan2(1, 2); string.sub("abcd", 1, 2)
				local i0 = os.clock()
				local i1 = tostring(42)
				local i2 = math.atan2(1, 2)
				local i3 = string.sub("abcdef", 2, 4)
				local i4 = bit32.replace(0, 3, 2, 2)
				local f1, f2 = math.modf(3.5)
				local s1, s2 = string.find("abcdef", "cd", 1, true)
				local r0a, r0b = pcall(r0)
				return #i1 + #i3 + i4 + f1 + (if f2 == 0.5 then 1 else 0) + (s1 or 0) + (s2 or 0) + (if r0a then r0b else 0) + (if i0 >= 0 then 1 else 0) + (if i2 > 0 then 1 else 0)
			end
			sink += testImports()

			-- 4. DirectBlocks GETTABLEKS+CALL (nargs=0..3, nrets=0 and 1)
			local mod = {
				f0 = function() sink += 1; return 2 end,
				f1 = function(a) sink += a; return a + 1 end,
				f2 = function(a, b) sink += a + b; return a * b end,
				f3 = function(a, b, c) sink += a + b + c; return a + b + c end,
			}
			mod.f0(); mod.f1(2); mod.f2(2, 3); mod.f3(1, 2, 3)
			sink += mod.f0() + mod.f1(2) + mod.f2(2, 3) + mod.f3(1, 2, 3)

			-- 5. DirectBlocks GETUPVAL+CALL (immutable upvalues, nargs=0..3, nrets=0 and 1)
			local u0 = function() sink += 1; return 1 end
			local u1 = function(a) sink += a; return a + 1 end
			local u2 = function(a, b) sink += a + b; return a + b end
			local u3 = function(a, b, c) sink += a + b + c; return a + b + c end
			local function callUpvals()
				u0(); u1(1); u2(1, 2); u3(1, 2, 3)
				return u0() + u1(2) + u2(2, 3) + u3(2, 3, 4)
			end
			sink += callUpvals()

			-- 6. DirectBlocks OP+RETURN terminators (fixedRetOne == true and false)
			local function rtAdd(a, b) return a + b end
			local function rtSub(a, b) return a - b end
			local function rtMul(a, b) return a * b end
			local function rtAddK(a) return a + 5 end
			local function rtSubK(a) return a - 2 end
			local function rtMulK(a) return a * 3 end
			local function rtKs(t) return t.v end
			local function rtTbl(t, k) return t[k] end
			local upConst = 17
			local function rtUv() return upConst end
			local function rtCall(x) return r1(x) end
			local function rtVar(mode, a, b, t, k)
				if mode == 0 then return 1, 2 end
				if mode == 1 then return a + b end
				if mode == 2 then return a - b end
				if mode == 3 then return a * b end
				if mode == 4 then return a + 5 end
				if mode == 5 then return a - 2 end
				if mode == 6 then return a * 3 end
				if mode == 7 then return t.v end
				if mode == 8 then return t[k] end
				if mode == 9 then return upConst end
				return r1(a)
			end
			local sampleT = { v = 9, [1] = 11, [2] = 13, a = 1, b = 2, c = 3 }
			sink += rtAdd(2, 3) + rtSub(5, 2) + rtMul(3, 4) + rtAddK(1) + rtSubK(5) + rtMulK(2) + rtKs(sampleT) + rtTbl(sampleT, 1) + rtUv() + rtCall(4)
			for m = 0, 10 do
				local rv = rtVar(m, 4, 3, sampleT, 1)
				sink += rv
			end

			-- 7. DirectBlocks branch pairs & straight-line pairs (mid-block and loop-latch)
			local arr = { 1, 2, 3, 4, 5, 6 }
			local dst = { 0, 0, 0, 0, 0, 0 }
			for i = 1, 5 do
				if i < 3 then sink += 1 end
				if i <= 3 then sink += 1 end
				if i > 2 then sink += 1 end
				if i >= 2 then sink += 1 end
				if i == 3 then sink += 1 end
				if i ~= 3 then sink += 1 end
				if arr[i] < 4 then sink += 1 end
				if arr[i] <= 4 then sink += 1 end
				if arr[i] > 2 then sink += 1 end
				if arr[i] >= 2 then sink += 1 end
				if sampleT.v then sink += 1 end
				if not sampleT.missing then sink += 1 end
				if arr[i] then sink += 1 end
				if not arr[99] then sink += 1 end
				dst[i] = arr[i]
			end
			for i = 1, 3 do
				sampleT.a = sampleT.a + i
				sampleT.b = sampleT.b + 1
			end
			for i = 1, 3 do
				sampleT.a = 1; sampleT.b = 2
			end
			for i = 1, 3 do
				dst[1] = arr[1]
			end
			for i = 1, 3 do
				sink = sink + arr[1]
			end
			for i = 1, 3 do
				local x, y = 10, 20
				sink += x + y + i
			end
			for i = 1, 3 do
				local a, b = "aa", "bb"
				sink += #a + #b + i
			end
			for i = 1, 3 do
				dst[i] = 7
			end
			for i = 1, 3 do
				local x = i * 2
				sink = sink + x
			end
			for i = 1, 3 do
				local x = (i - 1) * i
				sink += x
			end

			-- 8. Direct single-op handlers across latch, chain, and >CHAIN_LIMIT unchained blocks
			local function allOps(x, y, flag)
				local a1 = 10 - x
				local a2 = 20 / y
				local a3 = x // y
				local a4 = x // 2
				local a5 = x ^ 2
				local a6 = (x + 1) ^ 0.5
				local a7 = x ^ y
				local a8 = x / 2
				local a9 = x % 3
				local a10 = (flag and x) or y
				local a11 = (not flag) and 3 or 4
				local a12 = -x
				local a13 = #arr
				local a14 = arr[1]
				arr[2] = a14
				local a15 = a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + a10 + a11 + a12 + a13 + a14
				local s = 0
				for i = 1, 2 do s = 10 - i end
				for i = 1, 2 do s = 20 / (i + 1) end
				for i = 1, 2 do s = (i + 5) // 2 end
				for i = 1, 2 do s = i ^ 2 end
				for i = 1, 2 do s = i ^ 0.5 end
				for i = 1, 2 do s = (i + 1) / 2 end
				for i = 1, 2 do s = (i + 1) % 3 end
				for i = 1, 2 do s = -i end
				for i = 1, 2 do s = #arr end
				return math.floor(a15 + s)
			end
			sink += allOps(3, 2, true) + allOps(4, 2, false)

			-- 9. FORGPREP_NEXT (host next + custom function) & FORGPREP_INEXT
			local dict = { p = 3, q = 7 }
			for _, v in next, dict do sink += v end
			local function customNext(lim, cur)
				local nxt = (cur or 0) + 1
				if nxt <= lim then return nxt, nxt * 2 end
				return nil
			end
			for k, v in customNext, 4, nil do sink += k + v end
			for i, v in ipairs(arr) do sink += i + v end
			local okBadIter = pcall(function()
				local bad: any = 123
				for _ in bad do end
			end)
			assert(not okBadIter)

			-- 10. Direct fastcalls, single-op latches, DirectBlocks pairs, and loop exits
			local function extraDirectSuite()
			local total = 0
			local arr = { 10, 20, 30, 40, 50 }
			local dst = { 0, 0, 0, 0, 0 }
			local sampleT = { a = 5, b = 7 }
			local nested = { inner = { x = 9 } }

			-- 1. Direct fastcalls: vector.create, select, table.insert (runtime args prevent constant folding)
			if vector and vector.create then
				local function mkVec(vx, vy, vz)
					return vector.create(vx, vy, vz)
				end
				local v = mkVec(1, 2, 3)
				total += v.x + v.y + v.z
				local okBadVec = pcall(function()
					return mkVec("nope" :: any, 2, 3)
				end)
				assert(not okBadVec)
			end

			local function testSelect(...)
				local n = select("#", ...)
				local first = select(1, ...)
				local last = select(-1, ...)
				local oob = select(9, ...)
				local okZero = pcall(function(...)
					return select(0, ...)
				end, ...)
				assert(not okZero)
				return n + (first or 0) + (last or 0) + (if oob == nil then 1 else 0)
			end
			total += testSelect(4, 8, 12)

			local function pushVal(t, v)
				table.insert(t, v)
			end
			local insArr = { 1, 2 }
			pushVal(insArr, 3)
			total += insArr[3]
			local frozenT = table.freeze({ 1 })
			local okInsFrozen = pcall(function()
				pushVal(frozenT, 2)
			end)
			assert(not okInsFrozen)

			-- 2. Single-op loop bodies (not chainNext, not fused)
			local immUv = 13
			local mutUv = 17
			local function touchMut()
				mutUv += 1
				return mutUv
			end
			total += touchMut()
			local function singleOpLatches(x, y, idx, flag, n)
				local s: any = 0
				for _ = 1, n do s = nil end
				for _ = 1, n do s = true end
				for _ = 1, n do s = immUv end
				for _ = 1, n do s = mutUv end
				for _ = 1, n do s = arr[idx] end
				for _ = 1, n do s = sampleT.a end
				for _ = 1, n do s = arr[1] end
				for _ = 1, n do s = x - y end
				for _ = 1, n do s = x / y end
				for _ = 1, n do s = x % y end
				for _ = 1, n do s = x ^ y end
				for _ = 1, n do s = x // y end
				for _ = 1, n do s = x - 2 end
				for _ = 1, n do s = x / 2 end
				for _ = 1, n do s = x % 3 end
				for _ = 1, n do s = not flag end
				for _ = 1, n do s = -x end
				for _ = 1, n do s = #arr end
				for _ = 1, n do s = {} end
				for _ = 1, n do s = x and y end
				for _ = 1, n do s = x or y end
				for _ = 1, n do s = x and 7 end
				for _ = 1, n do s = x or 7 end
				-- Long straight-line chain (>24 ops) to hit chain-boundary AND/OR/ANDK/ORK
				local c1 = flag and x
				local c2 = flag or y
				local c3 = flag and 7
				local c4 = flag or 7
				local c5 = c1 and c2
				local c6 = c3 or c4
				local c7 = c5 and 3
				local c8 = c6 or 4
				local c9 = c7 and c8
				local c10 = c9 or c1
				local c11 = c10 and 5
				local c12 = c11 or 6
				local c13 = c12 and c2
				local c14 = c13 or c3
				local c15 = c14 and 8
				local c16 = c15 or 9
				local c17 = c16 and c4
				local c18 = c17 or c5
				local c19 = c18 and 10
				local c20 = c19 or 11
				local c21 = c20 and c6
				local c22 = c21 or c7
				local c23 = c22 and 12
				local c24 = c23 or 13
				local c25 = c24 and c8
				local nmChain = { val = 3, add = function(self, v) return self.val + v end }
				local nmHit = nmChain:add(x + y)
				local c26 = c25 or c9
				local c27 = c26 and 14
				local c28 = (c27 or 15) + nmHit
				return (if type(s) == "number" then s else 1) + (c28 :: number)
			end
			total += singleOpLatches(9, 2, 2, true, 2) + singleOpLatches(9, 2, 2, false, 2)

			-- Non-adjacent NAMECALL (expression arg separates NAMECALL from CALL)
			local nmObj = {
				m = function(self, v)
					return self.v + v
				end,
				v = 5,
			}
			total += nmObj:m(1 + 2)
			local okNmMiss = pcall(function()
				local a, b = 1, 2
				return ({}):noMethod(a + b)
			end)
			assert(not okNmMiss)

			-- 3. DUPCLOSURE with immutable upvalue (cache hit + miss) & multret-into-fixed-ret
			local function makeDup(c)
				local out = {}
				for i = 1, 2 do
					out[i] = function(v)
						return v + c
					end
				end
				return out[1], out[2]
			end
			local d1a, d1b = makeDup(10)
			local d2a, d2b = makeDup(20)
			total += d1a(1) + d1b(2) + d2a(3) + d2b(4)

			local function varargEcho(...)
				return ...
			end
			local function twoRet(a, b)
				return (a or 0) + 1, (b or 0) + 2
			end
			local mr1, mr2 = twoRet(varargEcho(3, 4))
			local mr3, mr4 = twoRet(varargEcho())
			total += mr1 + mr2 + mr3 + mr4

			-- 4. Early break/return inside FORN, FORGPREP_INEXT, FORGPREP_NEXT, FORGPREP (table, __iter, 1/2/3-var custom)
			local function loopExits()
				local acc = 0
				for i = 5, 1, -1 do
					acc += i
					if i == 3 then break end
				end
				for i, v in ipairs(arr) do
					acc += v
					if i == 2 then break end
				end
				local dict = { a = 1, b = 2, c = 3 }
				for _, v in pairs(dict) do
					acc += v
					break
				end
				for _, v in dict do
					acc += v
					break
				end
				local function gen1(lim, cur)
					local nxt = (cur or 0) + 1
					if nxt <= lim then return nxt end
					return nil
				end
				for v in gen1, 5, nil do
					acc += v
					if v == 2 then break end
				end
				local function gen2(lim, cur)
					local nxt = (cur or 0) + 1
					if nxt <= lim then return nxt, nxt * 3 end
					return nil
				end
				for k, v in gen2, 5, nil do
					acc += k + v
					if k == 2 then break end
				end
				local function gen3(lim, cur)
					local nxt = (cur or 0) + 1
					if nxt <= lim then return nxt, nxt * 2, nxt * 3 end
					return nil
				end
				for a, b, c in gen3, 5, nil do
					acc += a + b + c
					if a == 2 then break end
				end
				local iterTbl = setmetatable({ 7, 8, 9 }, {
					__iter = function(self)
						local i = 0
						return function()
							i += 1
							if i <= #self then return i, self[i] end
							return nil
						end
					end,
				})
				for i, v in iterTbl do
					acc += v
					if i == 2 then break end
				end
				-- Early return from nested loop
				local function earlyRetForn()
					for i = 1, 5 do
						if i == 3 then return i * 10 end
					end
					return 0
				end
				local function earlyRetInext()
					for i, v in ipairs(arr) do
						if i == 2 then return v end
					end
					return 0
				end
				local function earlyRetNext()
					for _, v in pairs(dict) do
						return v
					end
					return 0
				end
				local function earlyRetGen()
					for a, b, c in gen3, 5, nil do
						if a == 2 then return a + b + c end
					end
					return 0
				end
				-- Custom non-standard ipairs/pairs generators hitting runPairForgFallback
				local customIpairs = function(t)
					return function(st, idx)
						local ni = idx + 1
						if ni <= #st then return ni, st[ni] end
						return nil
					end, t, 0
				end
				local ipairs = customIpairs
				for i, v in ipairs(arr) do
					acc += v
					if i == 2 then break end
				end
				return acc + earlyRetForn() + earlyRetInext() + earlyRetNext() + earlyRetGen()
			end
			total += loopExits()

			-- 5. DirectBlocks: makeCallReturn (fixedRetOne == false), 2-arg call prep, LOADN+JUMPIF*, GETTABLE+JUMPIF, Section-8 pairs
			local function f0() return 1 end
			local function f1(a) return a + 1 end
			local function f2(a, b) return a + b end
			local function f3(a, b, c) return a + b + c end
			local function varRetDispatch(mode, a, b, c)
				if mode == 0 then
					return 1, 2
				elseif mode == 1 then
					return (f0())
				elseif mode == 2 then
					return (f1(a))
				elseif mode == 3 then
					return (f2(a, b))
				elseif mode == 4 then
					return (f3(a, b, c))
				end
				return immUv
			end
			local vr0a, vr0b = varRetDispatch(0, 1, 2, 3)
			total += vr0a + vr0b
				+ varRetDispatch(1, 1, 2, 3)
				+ varRetDispatch(2, 5, 2, 3)
				+ varRetDispatch(3, 5, 6, 3)
				+ varRetDispatch(4, 5, 6, 7)
				+ varRetDispatch(5, 5, 6, 7)

			-- 2-arg call prep (SUBK/ADDK/MOVE + 2-arg CALL)
			local function twoArgPrep(a, b)
				return f2(a, b - 1) + f2(a, b + 1) + f2(a, b)
			end
			total += twoArgPrep(4, 6)

			-- Backward/unchained LOADN + JUMPIF*
			local n = 0
			repeat n += 1 until n >= 3
			repeat n += 1 until n > 5
			repeat n -= 1 until n < 2
			repeat n -= 1 until n <= 0
			n = 1
			while n == 1 do n = 2 end
			while n ~= 4 do n += 1 end
			total += n

			-- GETTABLE + JUMPIF
			local gt1 = arr[1] or 99
			local gt2 = arr[99] or 77
			total += gt1 + gt2

			-- Section-8 latch & chain pairs + GETTABLEKS+CALL / GETUPVAL+CALL 0-arg
			local acc = 1
			for i = 1, 3 do acc = arr[i] + acc end
			local function midGettableAdd(t, i, x)
				local v = t[i] + x
				return v * 2
			end
			acc += midGettableAdd(arr, 1, acc)
			for _ = 1, 3 do acc = sampleT.a + 1 end
			for _ = 1, 3 do acc = nested.inner.x end
			dst[1] = arr[2]
			acc += dst[1]
			for i = 1, 3 do dst[i] = acc + i end
			for i = 1, 3 do sampleT.a = acc + i end
			local uVal, wVal = 3, 4
			for _ = 1, 3 do sampleT.a = uVal; sampleT.b = wVal end
			local xMul = 2
			for i = 1, 3 do acc = (acc - i) * xMul end
			-- Mutable upval 0-arg call (DirectBlocks makeUpvalCall uvMut, nrets == 1)
			local mutFn = function() return 11 end
			local function callMutFn()
				local v = mutFn()
				return v + 1
			end
			acc += callMutFn()
			mutFn = function() return 22 end
			acc += callMutFn()
			-- 2-return GETIMPORT 0-arg call (DirectBlocks makeConstCall nrets==2; non-fastcall global)
			local c2a, c2b = os.date()
			acc += (if type(c2a) == "string" and c2b == nil then 1 else 0)
			-- Dynamic (non-const) immutable upvalue DUPCLOSURE (cache hit + miss in Direct & Dispatch)
			local dynBase = ({ 10 })[1]
			local function makeDynClosure()
				local function f(v) return v + dynBase end
				return f
			end
			local dc1 = makeDynClosure()
			local dc2 = makeDynClosure()
			acc += dc1(5) + dc2(6) + (if dc1 == dc2 then 1 else 0)
			total += acc + dst[3] + sampleT.a + sampleT.b

			-- Runtime-bound Section-8 isLatch pairs + backward LOADN+JUMPIF* + parameter DUPCLOSURE
			local function latchPairs(n)
				local lArr = { 10, 20, 30, 40 }
				local lDst = { 0, 0, 0, 0 }
				local lT = { a = 5, b = 7 }
				local lNest = { inner = { x = 9 } }
				local lAcc = 1
				local pA: any, pB: any = 0, 0
				local lU, lW, lMul = 3, 4, 2
				for i = 1, n do lAcc = lArr[i] + lAcc end
				for _ = 1, n do lAcc = lT.a + 1 end
				for _ = 1, n do lAcc = lNest.inner.x end
				for i = 1, n do lDst[i] = lAcc + i end
				for i = 1, n do lT.a = lAcc + i end
				for _ = 1, n do lT.a = lU; lT.b = lW end
				for i = 1, n do lAcc = (lAcc - i) * lMul end
				for _ = 1, n do pA = 11; pB = 22 end
				for _ = 1, n do pA = "hello"; pB = "world" end
				for i = 1, n do pA = i; pB = 99 end
				local k = 0
				while k < 10 do
					k += 1
					if k <= 2 then continue end
					if k < 4 then continue end
					break
				end
				local g1 = lArr[n] or 99
				local g2 = lArr[n + 10] or 77
				return lAcc + lDst[n] + lT.a + lT.b + (if type(pA) == "number" then pA else #tostring(pA)) + (pB :: number) + k + g1 + g2
			end
			total += latchPairs(3)

			local function makeDupParam(x)
				return function(v) return v + x end
			end
			local dp1 = makeDupParam(10)
			local dp2 = makeDupParam(10)
			local dp3 = makeDupParam(20)
			total += dp1(1) + dp2(2) + dp3(3) + (if dp1 == dp2 then 1 else 0)

			-- Pass 1-3 Direct fast paths: string:byte/sub, xpcall, coroutine pcall/yield, latch calls, custom iterators, multret-4, tail setmetatable, while 2-op headers, fused arith
			local function fastPathSuite(n)
				local sum = 0
				local txt = "abcdef"
				for i = 1, n do
					sum += txt:byte(i) + #txt:sub(i)
				end
				local customObj = {
					byte = function(_, k) return k * 3 end,
					sub = function(_, k) return tostring(k) end,
				}
				sum += customObj:byte(2) + #customObj:sub(3)

				local function errHandler(e) return "H:" .. tostring(e) end
				local function retOk0() return 7 end
				local function retOk1(x) return x + 5 end
				local function retOk2(x, y) return x + y end
				local function boom0() error("e0") end
				local function boom1(x) error("e" .. tostring(x)) end
				local okX0, vX0 = xpcall(retOk0, errHandler)
				local okX1, vX1 = xpcall(boom0, errHandler)
				local okX2, vX2 = xpcall(retOk1, errHandler, 4)
				local okX3, vX3 = xpcall(boom1, errHandler, 9)
				local okX4 = pcall(function() return xpcall(retOk0, 123 :: any) end)
				local okX5 = pcall(function() return xpcall(retOk1, 123 :: any, 4) end)
				sum += (if okX0 then vX0 else 0) + (if not okX1 and type(vX1) == "string" then 1 else 0)
				sum += (if okX2 then vX2 else 0) + (if not okX3 and type(vX3) == "string" then 1 else 0)
				sum += (if not okX4 then 1 else 0) + (if not okX5 then 1 else 0)

				-- Latch calls + table.insert + buffer.write at loop latch
				local side = 0
				local function bump1(v) side += v end
				local function add0() return 2 end
				local function add1(v) return v + 1 end
				local function add2(u, v) return u + v end
				local lastV = 0
				for i = 1, n do lastV = add1(i) end
				sum += lastV
				for i = 1, n do lastV = add2(i, n) end
				sum += lastV
				for _ = 1, n do sum += add0() end
				for i = 1, n do sum += add1(i) end
				for i = 1, n do bump1(i) end
				local insArr = {}
				for i = 1, n do table.insert(insArr, i) end
				local bb = buffer.create(8)
				for i = 0, n - 1 do buffer.writeu8(bb, i, i + 10) end
				sum += side + #insArr + buffer.readu8(bb, 0)

				-- 2-op while headers (while i > 0; while p[x] ~= x; GETTABLE + JUMPIFEQ/NOTEQ)
				local wi = n
				while wi > 0 do
					sum += wi
					wi -= 1
				end
				local parent = { 1, 1, 2, 3 }
				local px = 4
				while parent[px] ~= px do
					px = parent[px]
				end
				local eqHits = 0
				for i = 1, 4 do
					if parent[i] == i then eqHits += 1 end
					if parent[i] ~= 1 then eqHits += 2 end
				end
				sum += px + eqHits

				-- Custom 1-var and 2-var iterators (FORGPREP custom isSingle)
				local function iter1(limit)
					local k = 0
					return function()
						k += 1
						if k <= limit then return k * 2 end
						return nil
					end
				end
				local function iter2(limit)
					local k = 0
					return function()
						k += 1
						if k <= limit then return k, k * 3 end
						return nil
					end
				end
				for v in iter1(n) do sum += v end
				for k, v in iter2(n) do sum += k + v end

				-- 4-return fast path, tail setmetatable, CONCAT+RETURN, 4-arg & vararg tail call
				local function ret4(x) return x, x + 1, x + 2, x + 3 end
				local q1, q2, q3, q4 = ret4(n)
				sum += q1 + q2 + q3 + q4
				local tagMt = { __index = { z = 9 } }
				local function mkObj(v) return setmetatable({ x = v }, tagMt) end
				local mo = mkObj(5)
				sum += mo.x + (mo :: any).z
				local function joinPair(a, b) return a .. b end
				sum += #joinPair("hi", "!")
				local function sum4(a, b, c, d) return a + b + c + d end
				local function tail4(x) return sum4(x, x + 1, x + 2, x + 3) end
				local function ret2() return 2, 3 end
				local function tailVar() return add2(ret2()) end
				sum += tail4(1) + tailVar()

				-- Fused arithmetic pairs (MUL+ADDK/SUBK/SUB, MULK+ADDK/SUBK, ADD+IDIVK, IDIVK+MODK, MOVE+SUB/MUL/ADDK)
				local fa, fb, fc = n, n + 2, n + 4
				local m1 = fa * fb + 1
				local m2 = fa * fb - 1
				local m3 = fa * fb - fc
				local m4 = fa * 3 + 1
				local m5 = fa * 3 - 1
				local m6 = (fa + fb) // 2
				local m7 = (fc // 2) + (fc % 3)
				local t1 = fa
				local s1 = fb - t1
				local t2 = fb
				local s2 = fc * t2
				local t3 = fc
				local s3 = t3 + 1
				sum += m1 + m2 + m3 + m4 + m5 + m6 + m7 + s1 + s2 + s3

				-- 5-return MULTRET_BRIDGE -> storeFixedRets (non-inlined, truncating + nil-padding) + deep pcall (>= 32)
				local ret5: any = function(x)
					return x, x + 1, x + 2, x + 3, x + 4
				end
				local b1, b2, b3, b4, b5, b6 = ret5(n)
				local c1, c2, c3 = ret5(n + 1)
				sum += b1 + b2 + b3 + b4 + b5 + (b6 or 0) + c1 + c2 + c3
				-- 4-arg and vararg 1-ret tail calls (parenthesized to force nrets == 1 isTailRet1)
				local sum4Dyn: any = sum4
				local add2Dyn: any = add2
				local ret2Dyn: any = ret2
				local function tailOne4(x) return (sum4Dyn(x, x + 1, x + 2, x + 3)) end
				local function tailOneVar() return (add2Dyn(ret2Dyn())) end
				sum += tailOne4(n) + tailOneVar()
				-- Non-single-step 2-var custom iterator (with conditional branch + break)
				for k, v in iter2(n + 2) do
					if k > n then break end
					sum += k + v
				end
				local function deepPcall(d)
					if d == 0 then return 1, 2, 3, 4, 5 end
					local ok, v = pcall(deepPcall, d - 1)
					return if ok then (v :: number) + 1 else 0
				end
				sum += deepPcall(34)
				local modHits = 0
				for i = 1, 6 do
					if i % 3 ~= 0 then modHits += 1 end
					if i % 2 == 0 then modHits += 2 end
				end
				sum += modHits
				return sum
			end
			total += fastPathSuite(3)

			return total
			end
			return sink + extraDirectSuite()
		]]
			-- Tier-1 Direct checkEpoch == true (sharedEnv sets hasSiblingEnvCtx == true while keeping policyEpoch == compiledEpoch)
			local epochSrc = [[
			local function calc(a, b, s, ...)
				local r1 = math.min(a, b) + math.min(a, 5) + math.max(a, b) + math.max(a, -10)
				local r2 = math.abs(a) + math.floor(b + 0.5) + math.sqrt(b)
				local r3 = bit32.band(b, 3) + bit32.bor(b, 1) + string.byte(s, 1)
				local r4 = select("#", ...) + select(1, ...)
				local r5 = 0
				if vector and vector.create then
					local v = vector.create(a, b, 1)
					r5 = v.x + v.y + v.z
				end
				return r1 + r2 + r3 + r4 + r5
			end
			local ok1 = calc(-3, 4, "A", 7, 8)
			local ok2 = calc(2, 9, "B", 5, 6)
			local okBad = pcall(function()
				return calc("x" :: any, 4, "A", 1)
			end)
			assert(not okBad)
			return math.floor((ok1 + ok2) * 100)
		]]
			local tier2Src = [[
			local _env = getfenv(1)
			local s = 0
			for i = "1", "3", "1" do
				s += i
			end
			local mtTbl = setmetatable({}, { __index = { hit = 4 } })
			local mtFn = setmetatable({}, {
				__index = function(_, k)
					return if k == "fn" then 5 else nil
				end,
			})
			local kHit, kFn, kMiss = "hit", "fn", "missing"
			local plainTbl = {}
			s += mtTbl[kHit] + mtFn[kFn] + (plainTbl[kMiss] or 0)
			local cObj = setmetatable({}, {
				__concat = function()
					return "xy"
				end,
			})
			local cat2 = cObj .. "a" .. "b"
			s += #cat2
			local function vTail()
				return 1, 2
			end
			local multList = { s, vTail() }
			s += multList[3]
			local function mkTbl(sz)
				return table.create(sz)
			end
			local tOk = mkTbl(4)
			local okOver = pcall(mkTbl, 20)
			local okBig = pcall(function()
				local t = {}
				for i = 1, 20 do
					t[i] = i
				end
			end)
			return s * 10 + #tOk + (if okOver then 1 else 0) + (if okBig then 1 else 0)
		]]
			for _, pair: { any } in { { covSrc, 1 }, { covSrc, 2 } } do
				local bc =
					assert(Parser.compile(pair[1] :: string, { optimizationLevel = pair[2] :: number })) :: string
				local r1: any = assert(VM.loadBytecode(bc, { resourceLimits = false }))()
				local r2: any = assert(VM.loadBytecode(bc, { instructionLimit = 5_000_000, resourceLimits = false }))()
				sert.eq(r1, r2)
			end

			-- Direct coroutine fast paths (separate chunk without setmetatable so Direct VM is eligible)
			local coFastSrc = [[
				local function errHandler(e) return "H:" .. tostring(e) end
				local function retOk0() return 7 end
				local function retOk1(x) return x + 5 end
				local function retOk2(x, y) return x + y end
				local function boom0() error("e0") end
				local function boom1(x) error("e" .. tostring(x)) end
				local co = coroutine.create(function()
					local a0, b0 = pcall(retOk0)
					local a1, b1 = pcall(retOk1, 6)
					local a2, b2 = pcall(retOk2, 3, 4)
					local e0 = pcall(boom0)
					local e1 = pcall(boom1, 1)
					local e2 = pcall(function(x, y) error(x + y) end, 1, 2)
					local x0, xv0 = xpcall(retOk0, errHandler)
					local x1, xv1 = xpcall(retOk1, errHandler, 8)
					local tot = (if a0 then b0 else 0)
						+ (if a1 then b1 else 0)
						+ (if a2 then b2 else 0)
						+ (if not e0 and not e1 and not e2 then 3 else 0)
						+ (if x0 then xv0 else 0)
						+ (if x1 then xv1 else 0)
					local function deepCoPcall(d)
						if d == 0 then return 1 end
						local ok0, v0 = pcall(deepCoPcall, d - 1)
						return if ok0 then (v0 :: number) + 1 else 0
					end
					tot += deepCoPcall(33)
					for i = 1, 3 do
						coroutine.yield(tot + i)
					end
					return tot
				end)
				local sum = 0
				for _ = 1, 4 do
					local rok, rv = coroutine.resume(co)
					if rok and type(rv) == "number" then sum += rv end
				end
				return sum
			]]
			local coBc = assert(Parser.compile(coFastSrc, { optimizationLevel = 2 })) :: string
			sert.eq(
				assert(VM.loadBytecode(coBc, { resourceLimits = false }))(),
				assert(VM.loadBytecode(coBc, { instructionLimit = 5_000_000, resourceLimits = false }))()
			)

			-- Frozen flag merge cache (Compiler.luau)
			local frozenFlags: any = table.freeze({ LuauBufferVectorFastcalls = true })
			local fbc1: string =
				assert((Parser :: any).compile("return 1", { optimizationLevel = 2, flags = frozenFlags }))
			local fbc2: string =
				assert((Parser :: any).compile("return 2", { optimizationLevel = 2, flags = frozenFlags }))
			expect(#fbc1 > 0 and #fbc2 > 0)

			-- Shared-env sibling module sets hasSiblingEnvCtx == true -> checkEpoch == true in Tier-1 Direct
			local epBc = assert(Parser.compile(epochSrc, { optimizationLevel = 2 })) :: string
			local sharedEnv = VM.createEnvironment({ globals = { customKey = 1 } })
			local _sib = assert(VM.loadBytecode(fbc1, { env = sharedEnv, resourceLimits = false }))
			local ep1: any = assert(VM.loadBytecode(epBc, { env = sharedEnv, resourceLimits = false }))()
			local ep2: any = assert(VM.loadBytecode(epBc, {
				env = VM.createEnvironment({ globals = { customKey = 1 } }),
				instructionLimit = 5_000_000,
				resourceLimits = false,
			}))()
			sert.eq(ep1, ep2)

			-- Tier-3 Dispatch (via coverage = {}) in-VM pcall fast error + DUPCLOSURE upval cache parity
			local dispErrBc = assert(Parser.compile(
				[[
				local function inner()
					error("boom", 1)
				end
				local ok1, e1 = pcall(inner)
				local ok2, e2 = pcall(function()
					error(42, 1)
				end)
				local ok3, e3 = pcall(function()
					error("raw", 0)
				end)
				local function makeDupParam(x)
					return function(v) return v + x end
				end
				local dp1 = makeDupParam(10)
				local dp2 = makeDupParam(10)
				local dp3 = makeDupParam(20)
				local sum = dp1(1) + dp2(2) + dp3(3)
				return ok1, tostring(e1), ok2, tostring(e2), ok3, e3, sum
			]],
				{ optimizationLevel = 2, coverageLevel = 1 }
			)) :: string
			local ok1: any, e1: any, ok2: any, e2: any, ok3: any, e3: any, dSum: any =
				assert(VM.loadBytecode(dispErrBc, {
					instructionLimit = 50_000,
					resourceLimits = { maxStringLength = 200, maxMemoryBytes = 100_000 },
				}))()
			sert.eq(ok1, false)
			expect(string.find(e1, "boom", 1, true) ~= nil, e1)
			sert.eq(ok2, false)
			expect(string.find(e2, "42", 1, true) ~= nil, e2)
			sert.eq(ok3, false)
			sert.eq(e3, "raw")
			sert.eq(dSum, 46)

			-- Tier-2 Threaded guarded slow paths (ThreadedLower __index + ThreadedCold concat/setlist/table.create)
			local t2Bc = assert(Parser.compile(tier2Src, { optimizationLevel = 2 })) :: string
			local rUnlim: any = assert(VM.loadBytecode(t2Bc, { resourceLimits = false }))()
			local rLimNoMem: any = assert(VM.loadBytecode(t2Bc, {
				instructionLimit = 100_000,
				resourceLimits = { maxTableSize = 8 },
			}))()
			local rLimFull: any = assert(VM.loadBytecode(t2Bc, {
				instructionLimit = 100_000,
				resourceLimits = { maxTableSize = 8, maxStringLength = 200, maxMemoryBytes = 100_000 },
			}))()
			sert.eq(rUnlim - rLimNoMem, 2)
			sert.eq(rLimNoMem, rLimFull)

			-- Tier-1 Direct & Tier-3 Dispatch DUPCLOSURE upvalue cache (LCT_VAL, LCT_UPVAL, LCT_REF, +0.0 vs -0.0)
			local dupUvSrc = [[
				local seed, seed2 = ...
				local mutSeed = seed
				local pair, nested, muts = {}, {}, {}
				local n = 2
				for i = 1, n do
					pair[i] = function()
						return seed + seed2
					end
					local function outer()
						return function()
							return seed + seed2
						end
					end
					nested[i] = outer()
					muts[i] = function(v)
						if v then mutSeed = v end
						return mutSeed
					end
				end
				return pair[1] == pair[2], nested[1] == nested[2], muts[1](nil)
			]]
			local dupBcDirect = assert(Parser.compile(dupUvSrc, { optimizationLevel = 2 })) :: string
			local dupFnDirect: any = assert(VM.loadBytecode(dupBcDirect, { resourceLimits = false }))
			local dp1a, dp1b, dp1c = dupFnDirect(10, 5)
			sert.eq(dp1a, true)
			sert.eq(dp1b, true)
			sert.eq(dp1c, 10)
			dupFnDirect(0.0, 1)
			dupFnDirect(-0.0, 1)

			local dupBcDisp = assert(Parser.compile(dupUvSrc, { optimizationLevel = 2, coverageLevel = 1 })) :: string
			local dupFnDisp: any = assert(VM.loadBytecode(dupBcDisp, { instructionLimit = 100_000 }))
			local dd1a, dd1b, dd1c = dupFnDisp(10, 5)
			sert.eq(dd1a, true)
			sert.eq(dd1b, true)
			sert.eq(dd1c, 10)
			dupFnDisp(0.0, 1)
			dupFnDisp(-0.0, 1)

			-- Parser.luau frozenOptsCache hit + miss (parse + compile)
			local frozenParseOpts: any = table.freeze({ captureComments = false })
			local pr1 = Parser.parse("return 1", frozenParseOpts)
			local pr2 = Parser.parse("return 2", frozenParseOpts)
			expect(pr1.status == "ok" and pr2.status == "ok")
			local frozenOpts: any = table.freeze({ optimizationLevel = 2 })
			local po1 = assert(Parser.compile("return 1", frozenOpts)) :: string
			local po2 = assert(Parser.compile("return 2", frozenOpts)) :: string
			expect(#po1 > 0 and #po2 > 0)
		end
	)

	test(
		"exercises Direct fastcalls (buffer, vector, raw/meta, tostring/tonumber, table), singleBoxedUpval, and DirectBlocks 3-op fusions",
		function()
			local src = [[
			local total = 0
			-- Buffer read/write fastcalls (2, 2K, 3) + fallback
			local b = buffer.create(32)
			for i = 0, 3 do
				buffer.writeu8(b, i, i + 10)
				total += buffer.readu8(b, i)
			end
			buffer.writeu16(b, 4, 300)
			buffer.writeu32(b, 8, 70000)
			buffer.writef32(b, 12, 1.5)
			buffer.writef64(b, 16, 2.25)
			total += buffer.readu16(b, 4) + buffer.readi16(b, 4) + buffer.readu32(b, 8) + buffer.readi32(b, 8)
			total += buffer.readf32(b, 12) + buffer.readf64(b, 16) + buffer.readi8(b, 0) + buffer.readu8(b, 1)
			local okBufOob = pcall(function() return buffer.readu8(b, 999) end)
			local okBufWOob = pcall(function() buffer.writeu8(b, 999, 1) end)
			assert(not okBufOob and not okBufWOob)

			-- Vector fastcalls (create, dot, cross, magnitude, normalize, abs, floor, ceil, sign, min, max, lerp) + fallback
			if vector and vector.create then
				local v1 = vector.create(3, 4, 0)
				local v2 = vector.create(1, 2, 3)
				local vc = vector.cross(v1, v2)
				local vd = vector.dot(v1, v2)
				local vm = vector.magnitude(v1)
				local vn = vector.normalize(v1)
				local va = vector.abs(vector.create(-1, -2, -3))
				local vf = vector.floor(vector.create(1.9, 2.1, 3.5))
				local vl = vector.lerp(v1, v2, 0.5)
				total += vd + vm + vc.x + vn.x + va.y + vf.z + vl.x
				local okVBad = pcall(function() return vector.dot(1 :: any, 2 :: any) end)
				local okVBad2 = pcall(function() return vector.magnitude("x" :: any) end)
				local okVBad3 = pcall(function() return vector.create("a" :: any, 1, 2) end)
				assert(not okVBad and not okVBad2 and not okVBad3)
			end

			-- Raw/metatable/string/table/tostring/tonumber fastcalls + fallbacks
			local t = {}
			rawset(t, "k", 42)
			local tRet = rawset(t, "k2", 8)
			total += rawget(t, "k") + rawget(tRet, "k2")
			local mt = { __index = { extra = 5 } }
			local sRet = setmetatable(t, mt)
			assert(getmetatable(sRet) == mt and getmetatable("hi") == "The metatable is locked")
			total += sRet.extra + string.len("hello") + string.byte("AB", 2) + string.byte("AB", 1)
			local okMtBad = pcall(function() return setmetatable(1 :: any, {}) end)
			assert(not okMtBad)
			local arr = {}
			table.insert(arr, 11)
			table.insert(arr, 22)
			total += arr[1] + arr[2]
			table.clear(arr)
			total += #arr
			local s4 = "a" .. tostring(1) .. "b" .. tostring(2)
			local s5 = "a" .. tostring(true) .. "b" .. tostring(nil) .. "!"
			total += #s4 + #s5 + (tonumber("12") :: number) + (tonumber(3) :: number)
			local okToStrObj = tostring(setmetatable({}, { __tostring = function() return "custom" end }))
			assert(okToStrObj == "custom")
			assert(type(s4) == "string" and typeof(s4) == "string")

			-- Native FORGPREP_INEXT, FORGPREP_NEXT, generalized FORGPREP (1-var, 2-var, 3-var)
			local list = { 10, 20, 30 }
			for idx, val in ipairs(list) do total += idx + val end
			local dict = { a = 1, b = 2, c = 3 }
			for _, val in pairs(dict) do total += val end
			for k, val in dict do total += #k + val end
			for k in dict do total += #k end
			for k, val, extra in dict do total += #k + val + (if extra == nil then 1 else 0) end

			-- Single-upval mutable/immutable & 2-upval closures + CLOSEUPVALS + lazy extractDirectMeta
			local escaped = {}
			for i = 1, 5 do
				local v = i
				local a, c = i, i * 2
				local function inc(d) v += d end
				local function get() return v end
				local function eval(x) return a * x + c end
				inc(3)
				inc(4)
				total += get() + eval(2)
				if i == 5 then
					escaped.get = get
					escaped.eval = eval
				end
			end

			-- DirectBlocks 2-op & 3-op call/arith/table/return fusions (use runtime args so -O2 doesn't constant-fold!)
			local xa, xb, xc, xd = ...
			local fns: { [string]: any } = {}
			function fns.fma3(x, y) return (x * 3 + y) % 997 end
			function fns.add3(a, b, c) return a + b + c end
			function fns.add3r(a, b, c) return c + (a + b) end
			function fns.mulAddRet(a, b, c) return a * b + c end
			function fns.mulAddKRet(x) return x * 5 + 3 end
			function fns.modAddRet(a, b) return (a + b) % 97 end
			function fns.modAddKRet(a) return (a + 5) % 97 end
			function fns.divAdd(a, b, c)
				local x = a / b + c
				local y = a / 3 + c
				local z = a + b + c
				local w = c + (a + b)
				return x + y + z + w
			end
			function fns.divKAdd(a, c) return a / 4 + c end
			function fns.subMod(a, b) return (a - b) % 13 end
			function fns.mulMod(a, b) return (a * b) % 13 end
			function fns.mulKMod(a) return (a * 7) % 13 end
			function fns.v0() total += 1 end
			function fns.v1(x) total += x end
			function fns.v2(x, y) total += x + y end
			function fns.r0() return 2 end
			function fns.r1(x) return x + 1 end
			function fns.r2(x, y) return x + y end
			local lf0, lf1 = fns.r0, fns.r1
			local mutSingle: any = fns.r0
			local mutOther: any = 1
			local function callMutSingle()
				local r = mutSingle()
				mutSingle()
				return r
			end
			local function callMutMulti()
				local r = mutSingle()
				mutSingle()
				return r + mutOther
			end
			mutSingle = function() return 3 end
			mutOther = 2
			total += callMutSingle() + callMutMulti()
			fns.v0(); fns.v1(xa); fns.v2(xa, xb)
			total += fns.fma3(xa, xb) + fns.add3(xa, xb, xc) + fns.add3r(xa, xb, xc)
			total += fns.mulAddRet(xa, xb, xc) + fns.mulAddKRet(xa) + fns.modAddRet(xa, xb) + fns.modAddKRet(xa)
			total += fns.divAdd(xa, xb, xc) + fns.divKAdd(xa, xc) + fns.subMod(xa, xb) + fns.mulMod(xa, xb) + fns.mulKMod(xa)
			local s0, s1 = 100, 1
			s0 = s0 - lf1(xa)
			s1 = s1 * lf1(xb)
			s0 = s0 - lf0()
			s1 = s1 * lf0()
			total += s0 + s1 + fns.r1(xa) + fns.r2(xa, xb)
			local pts = { { x = xa, y = xb, z = xc }, { x = xd, y = xb, z = xa } }
			for i = 1, 2 do
				local p = pts[i]
				total += (p.x + p.y) + (p.x - p.y) + (p.x * p.z)
			end
			local nums = { xa, xb, xc, xd }
			for i = 1, 4 do
				nums[i] = nums[i] + 1
				nums[i] = nums[i] + i
			end
			total += nums[4]
			local obj = { base = xa }
			function obj:add(n) return self.base + n end
			function obj:bump(n) self.base += n end
			local mv = nums[1]
			obj:bump(2)
			obj:bump(mv)
			obj:bump("0" :: any)
			obj:bump(xa + 1)
			total += obj:add(3) + obj:add(mv) + obj:add("1" :: any) + obj:add(xa + 1)
			-- Exercise xpcall, recursive pool (acquireSlow/releaseSlow), 6-arg concat, FORGPREP_NEXT non-nil ctrl & custom next, DirectBlocks remaining fusions
			local okXp1, xpV1 = xpcall(function() return xa + 1 end, function(e) return e end)
			local okXp2, xpV2 = xpcall(function() error("xpboom") end, function(e) return "caught:" .. tostring(e) end)
			local okXpBad = pcall(function() return xpcall(function() end, 123 :: any) end)
			assert(okXp1 and not okXp2 and not okXpBad and xpV1 == xa + 1 and string.find(xpV2, "xpboom", 1, true) ~= nil)
			local function recSum(n)
				if n <= 0 then return 1 end
				return n + recSum(n - 1)
			end
			total += recSum(5) + recSum(5)
			local function pairRets(n) return n, n + 1 end
			local function addOpen(a, b) return a + b end
			local opA, opB = pairRets(addOpen(pairRets(xa)))
			total += opA + opB
			local okP0 = pcall(function() end)
			local okP3, p3a, p3b, p3c = pcall(function() return 1, 2, 3 end)
			assert(okP0 and okP3 and p3a + p3b + p3c == 6)
			local idxN = if xa > 0 then 1 else 2
			local jv = nums[idxN] or 0
			total += jv
			if not nums[idxN] then total += 0 else total += 1 end
			for k, v in pairs(setmetatable({ m1 = 1, m2 = 2 }, {})) do total += #k + v end
			local sa, sb, sc = tostring(xa), tostring(xb), tostring(xc)
			local s6 = "a" .. sa .. "b" .. sb .. "c" .. sc
			total += #s6
			local k0 = next(dict)
			for k, v in next, dict, k0 do total += #k + v end
			local function myNext(tbl, prev)
				return next(tbl, prev)
			end
			for k, v in myNext, dict do total += #k + v end
			local dynKey = if xa > 0 then "k" else "k2"
			total += rawget(t, dynKey)
			if vector and vector.create then
				local vv = vector.create(xa, xb, xc)
				total += vv.x
			end
			local bOff = if xa > 0 then 1 else 0
			total += buffer.readu8(b, bOff)
			local q1, r1m = math.modf(mv)
			local q2, r2m = math.modf(3.5)
			local function f3(a, b, c) return a + b + c end
			local function tail3(a, b, c) return f3(a, b, c) end
			local lf2 = fns.r2
			local function runPairs(a, b, c, d, arr2, p2, idx2)
				local r = (a - b) * c + d
				local r2 = (a - b) * c
				arr2[idx2] = arr2[idx2] + a
				p2.x = a
				p2.y = b
				local c1 = lf0() + 5
				local c2 = lf1(a + 1)
				local c3 = lf2(a, b + 1)
				local c4 = a * lf0()
				if a < 10 then r += 1 end
				if a <= 10 then r += 1 end
				if not (a < 2) then r += 1 end
				if not (a <= 2) then r += 1 end
				return r + r2 + c1 + c2 + c3 + c4
			end
			total += q1 + r1m + q2 + r2m + tail3(xa, xb, xc) + runPairs(xa, xb, xc, xd, nums, pts[1], idxN)
			local tnArg: any = if xa > 0 then "42" else "0"
			local tnNum: any = if xb > 0 then 7 else 0
			local tn1 = tonumber(tnArg)
			local tn2 = tonumber(tnNum)
			local tnBad = tonumber({} :: any)
			assert(tnBad == nil)
			total += (tn1 :: number) + (tn2 :: number)
			return total, escaped
			]]
			local bc = assert(Parser.compile(src, { optimizationLevel = 2 })) :: string
			local fn: any = assert(VM.loadBytecode(bc, { name = "=direct_fast_cov", resourceLimits = false }))
			local res, esc = fn(7, 4, 3, 9)
			expect(type(res) == "number" and res > 0)
			-- Verify lazy ClosureMeta extraction works on table-escaped Direct closures!
			local uvs = assert(VM.getUpvalues(esc.get))
			sert.eq(#uvs, 1)
			sert.eq(uvs[1].value, 12)
			sert.eq(VM.setUpvalue(esc.get, 1, 100), true)
			sert.eq(esc.get(), 100)
			local cloned = assert(VM.cloneFunction(esc.eval))
			sert.eq(cloned(2), esc.eval(2))

			-- Separate Direct chunk for coroutine fast imports (cannot share chunk with setmetatable)
			local coBc = assert(Parser.compile(
				[[
				local xa, xb = ...
				local co = coroutine.create(function(x)
					local y = coroutine.yield(x + 1)
					return y * 2
				end)
				local ok1, y1 = coroutine.resume(co, xa)
				local st1 = coroutine.status(co)
				local curCo, isMain = coroutine.running()
				assert(curCo ~= nil or isMain ~= nil)
				local ok2, y2 = coroutine.resume(co, xb)
				assert(ok1 and ok2 and st1 == "suspended")
				return y1 + y2
			]],
				{ optimizationLevel = 2 }
			)) :: string
			local coFn: any = assert(VM.loadBytecode(coBc, { name = "=direct_co_cov", resourceLimits = false }))
			sert.eq(coFn(7, 4), 16)
		end
	)

	test("blocks mutable nested host overrides, external env mutation, and Sandbox _G reset leaks", function()
		-- AG-01: readOnly env with mutable nested override table must not bypass host wrappers
		local nested: { [string]: any } = {}
		local roEnv =
			RuntimeEnv.createEnvironment({ globals = { box = nested }, libraries = { "base" }, readOnly = true })
		nested.gf = getfenv
		local f1 = assert(Ouro.load("return type(box.gf), pcall(box.gf, 0)", {
			name = "=ag01",
			env = roEnv,
			resourceLimits = false,
		}))
		local tpe, okGf = f1()
		sert.eq(tpe, "function")
		-- Wrapped getfenv must either return the sandboxed env (not host _G) or reject escaping
		if okGf then
			local envRes = assert(Ouro.load("return box.gf(0) == _G", {
				name = "=ag01_check",
				env = roEnv,
				resourceLimits = false,
			}))()
			sert.eq(envRes, true)
		end

		-- AG-06: external mutation on custom mutable env invalidates Direct GETIMPORT/FASTCALL
		local customEnv = VM.createEnvironment()
		local fAbs = assert(Ouro.load("local x = ...; return math.abs(x)", {
			name = "=ag06_abs",
			env = customEnv,
			compile = { optimizationLevel = 2 },
			resourceLimits = false,
		}))
		sert.eq(fAbs(-7), 7)
		customEnv.math = {
			abs = function(_v: number)
				return 999
			end,
		}
		sert.eq(fAbs(-7), 999)

		-- AG-06 sibling chunk attachment bumps policyEpoch on existing context
		local shared2 = VM.createEnvironment()
		local cA = assert(Ouro.load("local x = ...; return math.abs(x)", {
			name = "=ag06_a",
			env = shared2,
			compile = { optimizationLevel = 2 },
			resourceLimits = false,
		}))
		sert.eq(cA(-3), 3)
		local cB = assert(Ouro.load("math = { abs = function() return 123 end }", {
			name = "=ag06_b",
			env = shared2,
			resourceLimits = false,
		}))
		cB()
		sert.eq(cA(-3), 123)

		-- AG-16: Sandbox:resetEnv() preserves _G revocation
		local sb = Ouro.sandbox()
		sb:set("_G", nil)
		local okG1, g1 = sb:eval("_G")
		sert.eq(okG1, true)
		sert.eq(g1, nil)
		sb:resetEnv()
		local okG2, g2 = sb:eval("_G")
		sert.eq(okG2, true)
		sert.eq(g2, nil)
	end)

	test("preserves Threaded pcall frame isolation, Dispatch hooks, and guarded bridge budgets", function()
		-- AG-02: Threaded multi-return pcall must not swallow subsequent uncaught error at same depth
		local fPcallErr = assert(Ouro.load(
			[[
			local function pair() return 10, 20 end
			local ok, a, b = pcall(pair)
			assert(ok and a == 10 and b == 20)
			error("uncaught_boom")
		]],
			{ name = "=ag02", instructionLimit = 50_000 }
		))
		local ok2, err2 = pcall(fPcallErr)
		sert.eq(ok2, false)
		expect(string.find(tostring(err2), "uncaught_boom", 1, true) ~= nil)

		-- AG-03: running Threaded then Dispatch in same process must not hijack Dispatch pcall recovery
		local fThreaded = assert(Ouro.load("local s = 0; for i = 1, 20 do s += i end; return s", {
			name = "=ag03_t",
			instructionLimit = 50_000,
		}))
		sert.eq(fThreaded(), 210)
		local lineHits = 0
		local fDispatch = assert(Ouro.load(
			[[
			local ok, msg = pcall(function() error("disp_err") end)
			return ok, msg
		]],
			{
				name = "=ag03_d",
				instructionLimit = 50_000,
				onLine = function()
					lineHits += 1
				end,
			}
		))
		local dOk, dMsg = fDispatch()
		sert.eq(dOk, false)
		expect(string.find(tostring(dMsg), "disp_err", 1, true) ~= nil)
		expect(lineHits > 0)

		-- AG-15: already-exhausted guarded closure invoked from Direct bridge rejects before side effects
		local sideEffect = 0
		local gEnv = VM.createEnvironment({ globals = {
			bump = function()
				sideEffect += 1
			end,
		} })
		local gChunk = assert(Ouro.load(
			[[
			local function burn()
				local s = 0
				for i = 1, 1000 do s += i end
				return s
			end
			local function ping()
				bump()
				return 42
			end
			return burn, ping
		]],
			{ name = "=ag15_g", env = gEnv, instructionLimit = 100 }
		))
		local burnFn, pingFn = gChunk()
		local okBurn = pcall(burnFn)
		sert.eq(okBurn, false)
		local dCaller = assert(Ouro.load(
			[[
			local fn = ...
			local function nest(n)
				if n == 0 then return pcall(fn) end
				return nest(n - 1)
			end
			return nest(34)
		]],
			{ name = "=ag15_d", resourceLimits = false }
		))
		local okPing, errPing = pcall(dCaller, pingFn)
		sert.eq(okPing, false)
		expect(string.find(tostring(errPing), "instruction limit", 1, true) ~= nil)
		sert.eq(sideEffect, 0)
	end)

	test("enforces DirectBlocks LOADN compare semantics, __newindex table limits, and DUPTABLE limits", function()
		-- AG-04: LOADN + JUMPIF*LT/LE must write register before branch so post-branch reads work
		local fLoadn = assert(Ouro.load(
			[[
			local function f(y)
				local x = 5
				if x < y then
					return x * 10 + y
				end
				return x + 100
			end
			local function g(y)
				local x = 5
				if x <= y then
					return x * 20 + y
				end
				return x + 200
			end
			return f(10), f(3), g(5), g(2)
		]],
			{ name = "=ag04", compile = { optimizationLevel = 2 }, resourceLimits = false }
		))
		local r1, r2, r3, r4 = fLoadn()
		sert.eq(r1, 60)
		sert.eq(r2, 105)
		sert.eq(r3, 105)
		sert.eq(r4, 205)

		-- AG-07: DispatchGuarded __newindex table proxy enforces maxTableSize
		local fProxy = assert(Ouro.load(
			[[
			local backing = {}
			local proxy = setmetatable({}, { __newindex = backing })
			for i = 1, 20 do
				proxy["k" .. i] = i
			end
			return backing
		]],
			{ name = "=ag07", resourceLimits = { maxTableSize = 5 } }
		))
		local okProxy, errProxy = pcall(fProxy)
		sert.eq(okProxy, false)
		expect(string.find(tostring(errProxy), "table size", 1, true) ~= nil)

		-- AG-08: ThreadedCold DUPTABLE enforces maxTableSize on constant templates
		local fDup = assert(Ouro.load(
			[[
			return { a = 1, b = 2, c = 3, d = 4, e = 5, f = 6 }
		]],
			{ name = "=ag08", instructionLimit = 50_000, resourceLimits = { maxTableSize = 3 } }
		))
		local okDup, errDup = pcall(fDup)
		sert.eq(okDup, false)
		expect(string.find(tostring(errDup), "table size", 1, true) ~= nil)
	end)

	test(
		"preserves Direct closure identity, error wording, vararg recovery, locked __iter, and recursion traces",
		function()
			-- VM-02: canonical closure identity across returned closure, table key, and getter
			local fId = assert(Ouro.load(
				[[
			local function g() return 77 end
			return g, { [g] = 42 }, function() return g end
		]],
				{ name = "=vm02", resourceLimits = false }
			))
			local g, tbl, getG = fId()
			sert.eq(g(), 77)
			sert.eq(tbl[g], 42)
			sert.eq(g, getG())

			-- AG-05 + Q1: returned Direct closure formats errors cleanly, keeps plain tables fast, unpacks >4000 rets
			local fRet = assert(Ouro.load(
				[[
			local function boom()
				error("guest_fail")
			end
			local function readPlain(t)
				return t.x + 1
			end
			local function many()
				local arr = table.create(4050, 9)
				return table.unpack(arr, 1, 4050)
			end
			return boom, readPlain, many
		]],
				{ name = "=ag05_q1", resourceLimits = false }
			))
			local boomFn, readPlainFn, manyFn = fRet()
			local okB, errB = pcall(boomFn)
			sert.eq(okB, false)
			expect(string.find(tostring(errB), "ag05_q1", 1, true) ~= nil)
			expect(string.find(tostring(errB), "Direct.luau", 1, true) == nil)
			sert.eq(readPlainFn({ x = 41 }), 42)
			local packed = table.pack(manyFn())
			sert.eq(packed.n, 4050)
			sert.eq(packed[1], 9)
			sert.eq(packed[4050], 9)

			-- VM-01: throwing vararg calls via host pcall must not leak varargSlotsByThread
			local fVa = assert(Ouro.load(
				[[
			local function throwVa(...)
				error("va_boom")
			end
			local function countVa(...)
				return select("#", ...)
			end
			return throwVa, countVa
		]],
				{ name = "=vm01", resourceLimits = false }
			))
			local throwVa, countVa = fVa()
			local args1000 = table.create(1000, 1)
			for _ = 1, 1100 do
				local ok = pcall(throwVa, table.unpack(args1000, 1, 1000))
				sert.eq(ok, false)
			end
			sert.eq(countVa(1, 2, 3, 4), 4)

			-- VM-03: Luau 0.750 error wording without internal VM chunk prefix across all 3 tiers
			local tierOpts = {
				{ name = "=vm03_d", resourceLimits = false },
				{ name = "=vm03_t", instructionLimit = 50_000 },
				{
					name = "=vm03_i",
					instructionLimit = 50_000,
					onLine = function() end,
				},
			}
			local vm03Src = [[
			local ok1, e1 = pcall(xpcall, 1, 2)
			local ok2, e2 = pcall(table.insert, nil, 1)
			local ok3, e3 = pcall(coroutine.resume, 1)
			return ok1, e1, ok2, e2, ok3, e3
		]]
			for _, opt in tierOpts do
				local f = assert(Ouro.load(vm03Src, opt :: any))
				local o1, e1, o2, e2, o3, e3 = f()
				sert.eq(o1, false)
				sert.eq(o2, false)
				sert.eq(o3, false)
				for _, msg in { tostring(e1), tostring(e2), tostring(e3) } do
					expect(string.find(msg, "Direct.luau", 1, true) == nil)
					expect(string.find(msg, "Threaded", 1, true) == nil)
					expect(string.find(msg, "Dispatch", 1, true) == nil)
				end
				expect(string.find(tostring(e1), "invalid argument #2 to 'xpcall'", 1, true) ~= nil)
			end

			-- AG-18: Direct setmetatable records locked __metatable for __iter
			local fIter = assert(Ouro.load(
				[[
			local t = setmetatable({ 10, 20, 30 }, {
				__metatable = "locked",
				__iter = function(self)
					local i = 0
					return function()
						i += 1
						if self[i] ~= nil then return i, self[i] * 2 end
						return nil
					end
				end,
			})
			local s = 0
			for _, v in t do s += v end
			return getmetatable(t), s
		]],
				{ name = "=ag18", resourceLimits = false }
			))
			local mtVal, iterSum = fIter()
			sert.eq(mtVal, "locked")
			sert.eq(iterSum, 120)

			-- AG-19: recursive Direct activations preserve caller frames for error(msg, 2)
			local fRec = assert(Ouro.load(
				[[
			local function rec(n)
				if n == 0 then
					error("rec_err", 2)
				end
				return rec(n - 1)
			end
			return pcall(rec, 3)
		]],
				{ name = "=ag19", resourceLimits = false }
			))
			local rOk, rErr = fRec()
			sert.eq(rOk, false)
			expect(string.find(tostring(rErr), "ag19:5: rec_err", 1, true) ~= nil)
		end
	)

	test("validates compiler/parser/disassembler edge cases and long decimal lexing", function()
		-- AG-09: Compiler rejects metatable CompileOptions
		local badOpts = setmetatable({}, {
			__index = function()
				return 2
			end,
		})
		local okOpt, errOpt = pcall(Parser.compile, "return 1", badOpts :: any)
		sert.eq(okOpt, false)
		expect(string.find(tostring(errOpt), "metatable", 1, true) ~= nil)

		-- AG-11: Parser frozenOptsCache does not cache stale unfrozen opts.profile
		local prof = { LuauSolverV2 = false }
		local frozenOpts = table.freeze({ profile = prof })
		local pr1 = Parser.parse("return 1", frozenOpts :: any)
		sert.eq(pr1.flags.LuauSolverV2, false)
		prof.LuauSolverV2 = true
		local pr2 = Parser.parse("return 1", frozenOpts :: any)
		sert.eq(pr2.flags.LuauSolverV2, true)

		-- AG-10: CompilerTypes aliased local annotation preserves resolved type
		local bcAliased = assert(Parser.compile(
			[[
			type Point = { x: number, y: number }
			type AliasPoint = Point
			local p: AliasPoint = { x = 3, y = 4 }
			return p.x + p.y
		]],
			{ optimizationLevel = 2 }
		)) :: string
		sert.eq(assert(VM.loadBytecode(bcAliased, { resourceLimits = false }))(), 7)

		-- AG-20: isParseResult uses rawget and does not trigger untrusted __index
		local touched = false
		local trap = setmetatable({}, {
			__index = function()
				touched = true
				return "bad"
			end,
		})
		local loadedTrap, trapErr = Ouro.load(trap :: any)
		sert.eq(loadedTrap, nil)
		expect(type(trapErr) == "string")
		sert.eq(touched, false)

		-- AG-22: Bytecode.disassemble frames direct caller on bad argument
		local okDis, errDis = pcall(Parser.Bytecode.disassemble, 123 :: any)
		sert.eq(okDis, false)
		expect(string.find(tostring(errDis), "BytecodeDisassembler.luau", 1, true) == nil)

		-- PERF-01: Long leading-zero decimal literal lexes and compiles cleanly
		local longDec = "return " .. string.rep("0", 100_000) .. "1"
		local bcLong = assert(Parser.compile(longDec, { optimizationLevel = 2 })) :: string
		sert.eq(assert(VM.loadBytecode(bcLong, { resourceLimits = false }))(), 1)
	end)

	test("exercises ThreadedLower intra-block chaining and direct leaf-call fast paths", function()
		local fChain = assert(Ouro.load(
			[[
			local obj = {
				k = 3,
				m0 = function(self) return self.k end,
				m1 = function(self, x) return (x * self.k + 1) % 997 end,
				mLoop = function(self, n)
					local s = 0
					for i = 1, n do s += i * self.k end
					return s
				end,
			}
			local function f0() return 1 end
			local function f1(a) return a + 2 end
			local function f2(a, b) return a * b - 1 end
			local function f3(a, b, c) return (a + b) * c end
			local function f4(a, b, c, d) return a + b + c + d end
			local function deep(n)
				if n <= 0 then return f2(3, 4) end
				return deep(n - 1) + 1
			end
			local acc = 0
			for i = 1, 20 do
				-- >12 chained straight-line ops + method/dot leaf calls + string method fast path
				local t1 = i + 1
				local t2 = t1 * 2
				local t3 = t2 - 1
				local t4 = t3 % 97
				local t5 = t4 // 2
				local t6 = t5 + t1
				local t7 = t6 - t2
				local t8 = t7 + t3
				local t9 = t8 + t4
				local t10 = t9 + t5
				local t11 = t10 + t6
				local t12 = t11 + t7
				local t13 = t12 + t8
				local t14 = t13 + t9
				f0()
				obj:m0()
				acc += t14 + f0() + f1(i) + f2(i, 3) + f3(i, 2, 4) + f4(1, 2, 3, i)
				acc += obj:m0() + obj:m1(i) + obj:mLoop(3) + ("abc"):byte(1)
			end
			acc += deep(20)
			return acc
		]],
			{ name = "=threaded_chain_cov", instructionLimit = 200_000 }
		))
		local res = fChain()
		expect(type(res) == "number" and res > 0)

		-- Exercise DirectBlocks 6b/5b fusions and Direct bit32/table.create/tostring fastcalls
		local fDirectCov = assert(Ouro.load(
			[[
			local function tak(x, y, z)
				if y >= x then return z end
				return tak(tak(x - 1, y, z), tak(y - 1, z, x), tak(z - 1, x, y))
			end
			local function openAbs(v) return math.abs(v) end
			local function openMin(a, b) return math.min(a, b) end
			local function openClamp(a, b) return math.max(a, 5) end
			local function openExt(n) return bit32.extract(n, 4, 8) end
			local function run(arr, rec, x, y, n)
				local acc = 0
				-- 6b: MODK/ADDK/SUBK/MULK/GETTABLE/GETTABLEKS/GETTABLEN/GETUPVAL + JUMPXEQK*
				local uv1, uv2 = false, 7
				local function checkSingleUv()
					if uv1 then acc += 1 end
					uv1 = not uv1
					if not uv1 then acc += 2 end
					return uv1
				end
				local function checkMultiUv()
					if uv1 then acc += 3 end
					if uv2 == 7 then acc += 4 end
					uv2 = 8
					if not uv1 then acc += 5 end
					return uv2
				end
				checkSingleUv()
				checkSingleUv()
				checkMultiUv()
				local function checkImmUv()
					if x == 10 then acc += 6 end
					if x ~= 99 then acc += 7 end
					return acc
				end
				checkImmUv()
				if x % 3 == 1 then acc += 10 end
				if x + 5 == 15 then acc += 11 end
				if x - 2 == 8 then acc += 12 end
				if x * 2 == 20 then acc += 13 end
				if arr[1] == 100 then acc += 14 end
				if arr[y] == 200 then acc += 15 end
				if rec.tag == "ok" then acc += 16 end
				if rec.miss == nil then acc += 17 end
				-- Runtime Direct fastcalls: bit32.extractk/extract/replace, table.create, tostring(table)
				local b1 = bit32.extract(n, 4, 8)
				local b2 = bit32.extract(n, y, 4)
				local b2b = bit32.extract(n, y)
				local b3 = bit32.replace(n, 0xF, 4, 4)
				local b4 = bit32.replace(n, 0xA, y)
				local tc1 = table.create(y)
				local tc2 = table.create(y, 9)
				local mtTbl = setmetatable({}, { __tostring = function() return "custom_s" end })
				local ts1 = tostring(mtTbl)
				local ts2 = tostring(tc1)
				return acc + b1 + b2 + b2b + b3 + b4 + tc2[2] + #ts1 + #ts2
					+ openAbs(-x) + openMin(x, y) + openClamp(y, 5) + openExt(n) + tak(6, 4, 2)
			end
			return run({ 100, 200 }, { tag = "ok" }, 10, 2, 0xABCD)
		]],
			{ name = "=direct_cov_6b", compile = { optimizationLevel = 2 }, resourceLimits = false }
		))
		local dcRes = fDirectCov()
		expect(type(dcRes) == "number" and dcRes > 0)

		-- Exercise Direct epoch-checked fastcalls (ownsEnv + _G), 3/4-arg 0/2/3-ret calls, single-uv branches, and 1-var custom iterator
		local fDirectMore = assert(Ouro.load(
			[[
			local _ = _G
			local function pair4(a, b, c, d) return a + b, c + d end
			local function tri3(a, b, c) return a, b, c end
			local function tri4(a, b, c, d) return a + d, b, c end
			local function void4(a, b, c, d) local _ = a + b + c + d end
			local flag = false
			local function flipSingle()
				if flag then
					flag = false
					return 1
				end
				if not flag then
					flag = true
					return 2
				end
				return 0
			end
			local flag2 = true
			local function flipMulti()
				if flag and flag2 then return 3 end
				if not flag2 then return 4 end
				return 5
			end
			local function iter1(lim)
				local i = 0
				return function()
					i += 1
					if i <= lim then return i end
					return nil
				end
			end
			local function work(x, y, s, arr)
				void4(1, 2, 3, 4)
				local p1, p2 = pair4(1, 2, 3, 4)
				local t1, t2, t3 = tri3(1, 2, 3)
				local u1, u2, u3 = tri4(1, 2, 3, 4)
				local s1 = flipSingle() + flipSingle() + flipMulti()
				local itSum = 0
				for v in iter1(4) do itSum += v end
				local m1 = math.abs(-x) + math.floor(x + 0.5) + math.ceil(x - 0.5) + math.sqrt(x)
				local m2 = math.min(x, y) + math.max(x, y) + math.clamp(x, 1, 5)
				local b1 = bit32.band(x, 7) + bit32.bor(x, 3) + bit32.bxor(x, 5) + bit32.lshift(y, 2) + bit32.rshift(x, 1)
				local b2 = bit32.bnot(y) + bit32.extract(x, 1, 2) + bit32.replace(x, 1, 1, 2)
				local rq = if rawequal(x, 10) then 1 else 0
				local tp = if type(s) == "string" then #string.sub(s, 1, 2) + (string.byte(s, 1) or 0) else 0
				table.insert(arr, 99)
				return p1 + p2 + t1 + t2 + t3 + u1 + u2 + u3 + s1 + itSum + m1 + m2 + b1 + b2 + rq + tp + #arr
			end
			return work(10, 3, "hello", { 1, 2 })
		]],
			{ name = "=direct_cov_more", compile = { optimizationLevel = 2 }, resourceLimits = false }
		))
		expect(type(fDirectMore()) == "number")

		-- Exercise ThreadedLower backward JUMPIF/JUMP, mismatched-arity CALL, pure table method, and 0/multi-return
		local fThreadedMore = assert(Ouro.load(
			[[
			local function ret0() return end
			local function ret3(a, b) return a or 0, b or 0, 7 end
			local function f2(a, b) return (a or 0) + (b or 0) end
			local function f4(a, b, c, d) return (a or 0) + (b or 0) + (c or 0) + (d or 0) end
			local hostObj = { kind = type, sub = string.sub }
			local s = 0
			local i = 0
			repeat
				i += 1
				s += i
			until i >= 10
			while i > 0 do
				i -= 1
				if i == 3 then continue end
				s += i
			end
			ret0()
			local a, b, c = ret3(1, 2)
			s += a + b + c + f2() + f2(1) + f2(1, 2, 3, 4) + f4() + f4(1) + f4(1, 2) + f4(1, 2, 3)
			s += #hostObj:kind() + #("abcdef"):sub(1, 3);
			("abcdef"):byte(1)
			return s
		]],
			{ name = "=threaded_cov_more", instructionLimit = 200_000 }
		))
		expect(type(fThreadedMore()) == "number")

		-- Exercise remaining DirectBlocks/Direct/ThreadedLower/ThreadedCold branches (DIVK+ADD, 2-ret GETIMPORT+CALL,
		-- 3-var/break FORG, guarded SETLIST, wide-stack method, recursive GETTABLEKS_CALL, and __add slow loop)
		local fEdgeDirect = assert(Ouro.load(
			[[
			local function divAdd(x, y) return x / 2 + y end
			local function impCalls(x)
				local i1, f1 = math.modf(x)
				local i2, f2 = math.modf(3.5)
				math.modf(2.25)
				local s1 = 0
				for k, v, z in { a = 1, b = 2, c = 3 } do
					assert(z == nil)
					s1 += v
					if s1 >= 2 then break end
				end
				for k in { a = 1, b = 2 } do
					if k ~= nil then break end
				end
				local uv = 5
				local function multiRetUv(flag)
					if flag then return 1, 2 end
					return uv
				end
				local a, b = multiRetUv(true)
				return divAdd(x, 1) + i1 + f1 + i2 + f2 + s1 + a + b + multiRetUv(false)
			end
			return impCalls(5.5)
		]],
			{ name = "=edge_direct_cov", compile = { optimizationLevel = 2 }, resourceLimits = false }
		))
		expect(type(fEdgeDirect()) == "number")

		local fEdgeThreaded = assert(Ouro.load(
			[[
			local function pair() return 10, 20 end
			local function tailPair() return pair() end
			local function retTwo(a, b) return a + 1, b + 2 end
			local recObj: any = {}
			recObj.down = function(n)
				if n <= 0 then return 1 end
				return recObj.down(n - 1) + 1
			end
			local wideObj = {
				big = function(self, x)
					local a1, a2, a3, a4, a5, a6, a7, a8 = x, x + 1, x + 2, x + 3, x + 4, x + 5, x + 6, x + 7
					local b1, b2, b3, b4, b5, b6, b7, b8 = a1, a2, a3, a4, a5, a6, a7, a8
					local c1, c2, c3, c4 = b1 + b8, b2 + b7, b3 + b6, b4 + b5
					return c1 + c2 + c3 + c4 + self.k
				end,
				k = 7,
			}
			local mt = { __add = function(lhs, rhs) return setmetatable({ v = lhs.v + rhs }, getmetatable(lhs)) end }
			local box = setmetatable({ v = 0 }, mt)
			for i = 1, 4 do
				box = box + i
			end
			local list = { 1, 2, 3, 4, 5 }
			local p1, p2 = tailPair()
			local q1, q2 = retTwo(p1, p2)
			return q1 + q2 + recObj.down(5) + wideObj:big(2) + box.v + #list
		]],
			{ name = "=edge_threaded_cov", instructionLimit = 200_000, resourceLimits = { maxTableSize = 32 } }
		))
		expect(type(fEdgeThreaded()) == "number")

		-- Exercise Direct host iterator, multret-arg call, plain non-clean env GETGLOBAL, DIVK+ADD, and DirectBlocks 5b/6b/T2
		local plainEnv = { baseVal = 7 }
		local fPlainGlobal = assert(Ouro.load("return baseVal + 3", {
			name = "=direct_plain_g",
			env = plainEnv,
			resourceLimits = false,
		}))
		sert.eq(fPlainGlobal(), 10)

		local fDirectWrap = assert(Ouro.load(
			[[
			local function div3Add(x, y) return x / 3 + y end
			local function pair() return 4, 5 end
			local function none() return end
			local function id2(a, b) return (a or 0) + 1, (b or 0) + 2 end
			local function makeBranchers(imm, aInit, bInit)
				local u1, u2 = aInit, bInit
				local function useMulti()
					u1 = not u1
					if u2 then return 11 end
					if not u2 then u2 = true return 12 end
					return 0
				end
				local function useImm()
					if imm == 10 then return 21 end
					return 22
				end
				return useMulti, useImm
			end
			local a1, b1 = id2(pair())
			local a2, b2 = id2(none())
			local words = 0
			for w in string.gmatch("alpha beta gamma", "%S+") do
				words += #w
			end
			local p1, p2 = string.find("hello world", "world")
			local r1, r2 = math.modf(3.75)
			tonumber("42")
			math.abs(-9)
			local um, ui = makeBranchers(10, true, false)
			local s = div3Add(9, 2) + a1 + b1 + a2 + b2 + words + (p1 or 0) + (p2 or 0) + r1 + r2 + um() + um() + ui()
			-- Backward LOADN + JUMPIF*LT/LE loops (non-chain target)
			local j = 0
			while 5 > j do j += 1 end
			local k = 0
			while 5 >= k do k += 1 end
			return s + j + k
		]],
			{ name = "=direct_wrap_cov", compile = { optimizationLevel = 2 }, resourceLimits = false }
		))
		expect(type(fDirectWrap()) == "number")

		local fThrSlow = assert(Ouro.load(
			[[
			local function m2(a, b) return (a or 0) + (b or 0), 1 end
			local function m3(a, b, c) return (a or 0) + (b or 0) + (c or 0), 1 end
			local r = m2() + m2(1) + m3() + m3(1, 2, 3, 4)
			local mt = {
				__add = function(lhs, rhs)
					return setmetatable({ v = lhs.v + rhs }, getmetatable(lhs))
				end,
			}
			local cur = setmetatable({ v = 0 }, mt)
			while cur.v < 3 do
				cur = cur + 1
			end
			-- Backward JUMPIF / JUMPIFNOT and JUMP hitting budget reload under Threaded
			local cnt = 0
			repeat
				cnt += 1
			until cnt >= 3000
			local cnt2 = 0
			while cnt2 < 3000 do
				cnt2 += 1
				if cnt2 % 2 == 0 then
					continue
				end
			end
			-- Wide-stack (>32 slots) method call + recursive GETTABLEKS_CALL
			local wide = {
				k = 1,
				huge = function(self, x)
					local v01, v02, v03, v04, v05, v06, v07, v08 = x, x, x, x, x, x, x, x
					local v09, v10, v11, v12, v13, v14, v15, v16 = x, x, x, x, x, x, x, x
					local v17, v18, v19, v20, v21, v22, v23, v24 = x, x, x, x, x, x, x, x
					local v25, v26, v27, v28, v29, v30, v31, v32 = x, x, x, x, x, x, x, x
					local v33, v34, v35 = x, x, x
					return v01 + v08 + v16 + v24 + v32 + v33 + v34 + v35 + self.k
				end,
			}
			local rec: any = {}
			rec.f = function(n)
				if n <= 0 then return 1 end
				return rec.f(n - 1) + 1
			end
			local big = { 1, 2, 3, 4, 5, 6, 7, 8 }
			return r + cur.v + cnt + cnt2 + wide:huge(1) + wide:huge(2) + rec.f(10) + #big
		]],
			{
				name = "=thr_slow_cov",
				instructionLimit = 200_000,
				resourceLimits = { maxTableSize = 32, maxMemoryBytes = 1_000_000 },
			}
		))
		expect(type(fThrSlow()) == "number")

		-- Exercise Direct recursive freeHead pop/push + closeAllUpvals across 0/1/2/3/4/5/vararg arities
		local fRecPools = assert(Ouro.load(
			[[
			local rem = 4
			local function rec0()
				local captured = rem
				local function get() return captured end
				if rem <= 0 then return get() end
				rem -= 1
				return rec0() + get()
			end
			local function rec1(n)
				local c = n
				local function g() return c end
				if n <= 0 then return g() end
				return rec1(n - 1) + g()
			end
			local function rec2(n, acc)
				local cap = n
				local function g() return cap end
				if n <= 0 then return acc + g() end
				return rec2(n - 1, acc + n) + g()
			end
			local function rec3(n, a, b)
				local cap = n
				local function g() return cap end
				if n <= 0 then return a + b + g() end
				return rec3(n - 1, a + 1, b + 2) + g()
			end
			local function rec4(n, a, b, c)
				local cap = n
				local function g() return cap end
				if n <= 0 then return a + b + c + g() end
				return rec4(n - 1, a + 1, b, c) + g()
			end
			local function rec5(n, a, b, c, d)
				if n <= 0 then return a + b + c + d end
				return rec5(n - 1, a + 1, b, c, d)
			end
			local function recVa(n, ...)
				local cap = n
				local function g() return cap end
				if n <= 0 then return select("#", ...) + g() end
				return recVa(n - 1, ...) + g()
			end
			local function recMulti(n, a, b)
				if n <= 0 then return a, b end
				if n == 1 then return a + b end
				local x = recMulti(n - 1, a + 1, b + 1)
				return x + 1
			end
			local voidAcc = 0
			local function recVoid(n)
				voidAcc += n
				if n > 0 then recVoid(n - 1) end
			end
			local function recPair(n, a)
				if n <= 0 then return a, a + 1 end
				local x, y = recPair(n - 1, a + 1)
				return x + 1, y + 1
			end
			local tot = 0
			for _ = 1, 2 do
				rem = 4
				recVoid(4)
				local px, py = recPair(4, 1)
				tot += rec0() + rec1(4) + rec2(4, 0) + rec3(4, 1, 2) + rec4(4, 1, 2, 3) + rec5(4, 1, 2, 3, 4) + recVa(4, 9, 8) + recMulti(4, 1, 2) + px + py + voidAcc
			end
			-- Dynamic 4-arg 3-ret call, multret-arg 4-ret call, and host-returned void closures (0..3 params)
			local tFns: { [string]: any } = {
				f4r3 = function(a, b, c, d) return a + d, b, c end,
				f4r4 = function(a, b, c, d) return (a or 0), (b or 0), (c or 0), (d or 0) end,
				pair0 = function() return 1, 2 end,
				none0 = function() return end,
			}
			local c1, c2, c3 = tFns.f4r3(1, 2, 3, 4)
			local d1, d2, d3, d4 = tFns.f4r4(tFns.pair0())
			local e1, e2, e3, e4 = tFns.f4r4(tFns.none0())
			local function tail0() return tFns.pair0() end
			local x1, x2 = tail0()
			local v0 = function() voidAcc += 1 end
			local v1 = function(a) voidAcc += a end
			local v2 = function(a, b) voidAcc += a + b end
			local v3 = function(a, b, c) voidAcc += a + b + c end
			local r4 = function(a, b, c, d) return a + b + c + d end
			local r5 = function(a, b, c, d, e) return a + b + c + d + e end
			local p0 = function() return 1, 2 end
			local p1 = function(a) return a, a + 1 end
			local p2 = function(a, b) return a + 1, b + 1 end
			local m0 = function() if voidAcc > 0 then return 1, 2 end return 0 end
			local m1 = function(a) if a > 0 then return a, a + 1 end return 0 end
			local m2 = function(a, b) if a > 0 then return a, b end return 0 end
			local m3 = function(a, b, c) if a > 0 then return a, b, c end return 0 end
			return tot + c1 + c2 + c3 + d1 + d2 + d3 + d4 + e1 + e2 + e3 + e4 + x1 + x2,
				v0, v1, v2, v3, r4, r5, p0, p1, p2, m0, m1, m2, m3
		]],
			{ name = "=direct_rec_pools", compile = { optimizationLevel = 1 }, resourceLimits = false }
		))
		local rpTot, v0, v1, v2, v3, r4, r5, p0, p1, p2, m0, m1, m2, m3 = fRecPools()
		expect(type(rpTot) == "number")
		v0()
		v1(1)
		v2(1, 2)
		v3(1, 2, 3)
		sert.eq(r4(1, 2, 3, 4), 10)
		sert.eq(r5(1, 2, 3, 4, 5), 15)
		local pa, pb = p0()
		sert.eq(pa + pb, 3)
		local pc, pd = p1(3)
		sert.eq(pc + pd, 7)
		local pe, pf = p2(2, 4)
		sert.eq(pe + pf, 8)
		m0()
		m1(1)
		m2(1, 2)
		m3(1, 2, 3)

		-- Exercise Direct 2-var custom iterator, ThreadedCold NEWTABLE/SETLIST/unfused NAMECALL, and Dispatch LCT_UPVAL + xpcall traceback
		local fIter2 = assert(Ouro.load(
			[[
			local function iter2(n)
				local i = 0
				return function()
					i += 1
					if i <= n then return i, i * 10 end
					return nil
				end
			end
			local s = 0
			for a, b in iter2(4) do s += a + b end
			return s
		]],
			{ name = "=direct_iter2", compile = { optimizationLevel = 2 }, resourceLimits = false }
		))
		sert.eq(fIter2(), 110)

		local fColdLim = assert(Ouro.load(
			[[
			local function pair() return 1, 2 end
			local o = { f = function(self, a, b) return a + b end }
			local s = o:f(pair())
			local ok1 = pcall(function() return { 1, 2, 3, 4, 5, 6 } end)
			return s, ok1
		]],
			{
				name = "=thr_cold_lim",
				instructionLimit = 50_000,
				resourceLimits = { maxTableSize = 3, maxMemoryBytes = 100_000 },
			}
		))
		local cs, okBig = fColdLim()
		sert.eq(cs, 3)
		sert.eq(okBig, false)

		local fDispCov = assert(Ouro.load(
			[[
			local outer = 10
			local function make()
				return function()
					outer += 1
					return outer
				end
			end
			local obj = { mul = function(self, x) return x * 3 end }
			local ok, tb = xpcall(function() error("disp_xp") end, function(e) return tostring(e) end)
			return make()() + obj:mul(4) + math.abs(-2), ok, tb
		]],
			{
				name = "=disp_cov",
				instructionLimit = 50_000,
				onLine = function() end,
			}
		))
		local dv, dok = fDispCov()
		sert.eq(dv, 25)
		sert.eq(dok, false)
	end)

	test(
		"covers release audit regressions across Direct, Threaded, Verifier, PatternMatch, ResourceLimits, Sandbox, and API",
		function()
			-- 1. MULTRET_BRIDGE (>4000 return values) into fixed-ret calls, xpcall, coroutine.resume/wrap
			local fBridge = assert(Ouro.load([[
			local big = {}
			for i = 1, 4100 do big[i] = i end
			local function retBig()
				return table.unpack(big, 1, 4100)
			end
			local a1 = retBig()
			local b1, b2 = retBig()
			local c1, c2, c3 = retBig()
			local d1, d2, d3, d4 = retBig()
			local xok, x1, x2 = xpcall(retBig, function(e) return e end)
			local co = coroutine.create(retBig)
			local rok, r1, r2 = coroutine.resume(co)
			local wfn = coroutine.wrap(retBig)
			local w1, w2 = wfn()
			return a1, b1 + b2, c1 + c2 + c3, d1 + d2 + d3 + d4, xok and x1 == 1 and x2 == 2, rok and r1 == 1 and r2 == 2, w1 == 1 and w2 == 2
		]]))
			local a1, bsum, csum, dsum, xpass, rpass, wpass = fBridge()
			sert.eq(a1, 1)
			sert.eq(bsum, 3)
			sert.eq(csum, 6)
			sert.eq(dsum, 10)
			sert.eq(xpass, true)
			sert.eq(rpass, true)
			sert.eq(wpass, true)

			-- 2. T2/T3 self-aliasing call f(f) and OP+RETURN open upvalue capture
			local fAlias = assert(Ouro.load([[
			local function id(x) return x end
			local r1 = id(id)
			local function mk(v)
				local x = v
				local function get() return x end
				x = v + 5
				return get
			end
			local g = mk(10)
			return r1 == id, g()
		]]))
			local aliasOk, uvVal = fAlias()
			sert.eq(aliasOk, true)
			sert.eq(uvVal, 15)

			-- 3. 2500+ sequential if-branches do not overflow Luau stack in Direct
			local parts = { "local x = 0" }
			for i = 1, 2500 do
				parts[#parts + 1] = "if x == " .. tostring(i) .. " then x += 1 end"
			end
			parts[#parts + 1] = "return x"
			local fChain = assert(Ouro.load(table.concat(parts, "\n")))
			sert.eq(fChain(), 0)

			-- 4. Direct coroutine.resume / wrap format errors cleanly without VM internal paths & handle interleaved yields
			local fCoErr = assert(Ouro.load(
				[[
			local co = coroutine.create(function()
				local t = nil
				return t.missing
			end)
			local ok, err = coroutine.resume(co)
			local c1 = coroutine.create(function()
				local a = coroutine.yield(10)
				return a + 1
			end)
			local c2 = coroutine.create(function()
				local b = coroutine.yield(20)
				return b + 2
			end)
			local _, y1 = coroutine.resume(c1)
			local _, y2 = coroutine.resume(c2)
			local _, r1 = coroutine.resume(c1, y2)
			local _, r2 = coroutine.resume(c2, y1)
			return ok, err, r1, r2
		]],
				{ name = "=co_fmt" }
			))
			local coOk, coErr, r1, r2 = fCoErr()
			sert.eq(coOk, false)
			expect(string.find(tostring(coErr), "Direct", 1, true) == nil)
			expect(string.find(tostring(coErr), "co_fmt:", 1, true) ~= nil)
			sert.eq(r1, 21)
			sert.eq(r2, 12)

			-- 5. Direct entry argument aliased VM environment invalidates fastTableWrite safely
			local envAlias = VM.createEnvironment()
			local fEnvArg = assert(Ouro.load(
				[[
			local target = ...
			local before = math.abs(-4)
			target.math = { abs = function(x) return x * 10 end }
			return before, math.abs(-4)
		]],
				{ env = envAlias }
			))
			local eBefore, eAfter = fEnvArg(envAlias)
			sert.eq(eBefore, 4)
			sert.eq(eAfter, -40)

			-- 6. Threaded DIRECT_CALL policyEpoch bump & backedge reloadBudget policyEpoch recompile
			local okThr, thrRes = Ouro.run([[
			local function bump()
				math = { abs = function(x) return -x * 5 end }
				return 1
			end
			local a = math.abs(-2)
			local b = bump()
			local c = math.abs(-2)
			return a, b, c
		]])
			sert.eq(okThr, true)
			sert.eq(thrRes, 2)

			-- 7. PatternMatch 2^31 / math.huge init parity with host Luau
			local okPat, p1, p2, p3 = Ouro.run(
				[[
			local s = "hello"
			local a = string.find(s, "h", 2147483648)
			local b = string.match(s, "h", math.huge)
			local c, n = string.gsub(s, "l", "L", 2147483648)
			return a, b, c, n
		]],
				{ preset = "strict" }
			)
			sert.eq(okPat, true)
			local ha = string.find("hello", "h", 2147483648)
			local hb = string.match("hello", "h", math.huge)
			local hc = string.gsub("hello", "l", "L", 2147483648)
			sert.eq(p1, ha)
			sert.eq(p2, hb)
			sert.eq(p3, hc)

			-- 8. ResourceLimits string.rep ignores 3rd arg; table.pack enforces maxTableSize=0; rawset(_G) tracks envInitialKeys
			local okRep, repVal = Ouro.run('return string.rep("ab", 3, string.rep("Z", 100000))', {
				resourceLimits = { maxStringLength = 100_000 },
			})
			sert.eq(okRep, true)
			sert.eq(repVal, "ababab")
			local okPack, packErr = Ouro.run("return table.pack()", {
				resourceLimits = { maxTableSize = 0 },
			})
			sert.eq(okPack, false)
			expect(string.find(tostring(packErr), "table size limit", 1, true) ~= nil)

			-- 9. Verifier rejects LOP_NEWTABLE with b > 26
			local Opcodes = Ouro.Bytecode.Opcodes
			local Tags = Ouro.Bytecode.Tags
			local badNewTable = {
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
						sizecode = 3,
						code = {
							bit32.bor(Opcodes.LOP_NEWTABLE, bit32.lshift(0, 8), bit32.lshift(27, 16)),
							0,
							bit32.bor(Opcodes.LOP_RETURN, bit32.lshift(0, 8), bit32.lshift(1, 16)),
						},
						kTypes = {},
						kValues = {},
						p = {},
						linedefined = 0,
					},
				},
			}
			local validNt, ntErr = Ouro.Bytecode.verify(badNewTable :: any)
			sert.eq(validNt, false)
			expect(string.find(tostring(ntErr), "NEWTABLE", 1, true) ~= nil)

			-- 10. Sandbox hardening: locked metatable, read-only props, false hook clearing, inheritHost hide, eval empty rejection
			local sbx = Ouro.sandbox({
				preset = "strict",
				onLine = function() end,
			})
			sert.eq(getmetatable(sbx :: any), "locked")
			local okMut = pcall(function()
				(sbx :: any).preset = "trusted"
			end)
			sert.eq(okMut, false)
			local forked = sbx:fork({ onLine = false })
			local okFork, forkVal = forked:run("return 1 + 2")
			sert.eq(okFork, true)
			sert.eq(forkVal, 3)

			local hostSbx = Ouro.sandbox({ preset = "balanced", inheritHost = true })
			hostSbx:set("print", nil)
			local okHide, hideVal = hostSbx:eval("print")
			sert.eq(okHide, true)
			sert.eq(hideVal, nil)

			local okEmpty, emptyErr = Ouro.eval("   -- comment only  ")
			sert.eq(okEmpty, false)
			sert.eq(Ouro.classifyError(emptyErr), "syntax")

			-- 11. Ouro.classifyError & @native raw-source chunkname & malformed ParseResult recovery
			sert.eq(Ouro.classifyError("line 1, col 1: Expected identifier\n  1 | local =\n    | ^"), "syntax")
			sert.eq(Ouro.classifyError("some runtime message mentioning syntax error in prose"), "runtime")
			local fnNative = assert(Ouro.load("--!native\nerror('boom')"))
			local okNat, natErr = pcall(fnNative)
			sert.eq(okNat, false)
			expect(string.find(tostring(natErr), '[string "', 1, true) ~= nil)

			local badBc, badPrErr = Ouro.compile({ status = "ok", root = 1, arena = {} } :: any)
			sert.eq(badBc, nil)
			expect(type(badPrErr) == "string")
			-- Pool lock must remain clean after malformed ParseResult error
			local okAfter = Ouro.compile("return 42")
			expect(type(okAfter) == "string")
		end
	)

	test("verifies F01-F07, F15-F16, Q04, and Q06 VM correctness regressions across all tiers", function()
		-- F01 + F06: inner pcall inside xpcall under Dispatch (onLine) and Threaded (coverageLevel = 1),
		-- plus inner pcall across a host callback boundary inside xpcall.
		local f01Src = [[
			local hostInvoke = ...
			local sawErr, sawInnerOk, sawHostOk, sawTrace = nil, nil, nil, false
			local okOuter, resOuter = xpcall(function()
				local ok1, e1 = pcall(function()
					error("inner-boom")
				end)
				sawInnerOk = (not ok1) and string.find(tostring(e1), "inner-boom", 1, true) ~= nil
				local ok2, e2 = pcall(function()
					return hostInvoke(function()
						local ok3, e3 = pcall(function()
							error("nested-host-boom")
						end)
						return ok3, e3
					end)
				end)
				sawHostOk = ok2 and (not e2)
				error("outer-boom")
			end, function(e)
				sawErr = tostring(e)
				local tb = debug.traceback()
				sawTrace = string.find(tb, "outer-boom", 1, true) ~= nil or #tb > 0
				return "handled:" .. sawErr
			end)
			return okOuter, resOuter, sawInnerOk, sawHostOk, sawTrace
		]]
		local function hostInvoke(fn: any): ...any
			return fn()
		end
		local f01Bc = assert(Parser.compile(f01Src, { optimizationLevel = 2, coverageLevel = 1 })) :: string
		for _, modeOpts in
			{
				{ name = "=f01_dispatch", onLine = function() end, resourceLimits = false } :: any,
				{ name = "=f01_coverage", resourceLimits = false } :: any,
			}
		do
			local fn = assert(VM.loadBytecode(f01Bc, modeOpts))
			local okOuter, resOuter, sawInnerOk, sawHostOk, sawTrace = fn(hostInvoke)
			sert.eq(okOuter, false)
			expect(
				string.find(tostring(resOuter), "handled:", 1, true) ~= nil
					and string.find(tostring(resOuter), "outer-boom", 1, true) ~= nil,
				"xpcall handler receives outer error cleanly"
			)
			sert.eq(sawInnerOk, true)
			sert.eq(sawHostOk, true)
			sert.eq(sawTrace, true)
		end

		-- F02: xpcall identity matches _G.xpcall on freshly constructed environments and Sandbox presets
		local freshEnv = VM.createEnvironment()
		sert.eq(freshEnv.xpcall, freshEnv._G.xpcall)
		local sbF02 = Ouro.sandbox({ preset = "strict" })
		sert.eq(sbF02.env.xpcall, sbF02.env._G.xpcall)
		local okXp, resXp = assert(sbF02:load([[
			return xpcall(function() error("sb-xp") end, function(e) return "caught:" .. tostring(e) end)
		]]))()
		sert.eq(okXp, false)
		expect(string.find(tostring(resXp), "caught:", 1, true) ~= nil, "sandbox xpcall executes cleanly")

		-- F03: crafted LOP_FASTCALL2K LBF_BIT32_EXTRACTK with out-of-range kVal falls back cleanly
		local bcbF03 = BytecodeBuilder.new()
		local pf03 = bcbF03:beginFunction(1, false)
		local kBad = bcbF03:addConstantNumber(1024)
		local kBit32 = bcbF03:addConstantString("bit32")
		local kExtract = bcbF03:addConstantString("extract")
		local iidF03 = BytecodeBuilder.getImportId(kBit32, kExtract)
		local kImp = bcbF03:addImport(iidF03)
		local kOne = bcbF03:addConstantNumber(1)
		local kTwo = bcbF03:addConstantNumber(2)
		bcbF03:emitABC(Opcodes.LOP_FASTCALL2K, BytecodeDefs.Builtins.LBF_BIT32_EXTRACTK, 0, 6)
		bcbF03:emitAux(kBad)
		bcbF03:emitAD(Opcodes.LOP_GETIMPORT, 1, kImp)
		bcbF03:emitAux(iidF03)
		bcbF03:emitABC(Opcodes.LOP_MOVE, 2, 0, 0)
		bcbF03:emitAD(Opcodes.LOP_LOADK, 3, kOne)
		bcbF03:emitAD(Opcodes.LOP_LOADK, 4, kTwo)
		bcbF03:emitABC(Opcodes.LOP_CALL, 1, 4, 2)
		bcbF03:emitABC(Opcodes.LOP_RETURN, 1, 2, 0)
		bcbF03:endFunction(5, 0)
		bcbF03:setMainFunction(pf03)
		bcbF03:finalize()
		local fnF03 = assert(VM.loadBytecode(bcbF03:getBytecode(), { name = "=f03", resourceLimits = false }))
		sert.eq(fnF03(0b1110), 3)

		-- F04: cross-module shared env invalidates fastTableWrite without _G constant
		local sharedEnvF04 = VM.createEnvironment()
		local readerF04 = assert(Ouro.load(
			[[
			return function(x) return math.abs(x) end
		]],
			{ name = "=f04_reader", env = sharedEnvF04, resourceLimits = false }
		))()
		local mutatorF04 = assert(Ouro.load(
			[[
			return function(target, replacement)
				target.math = replacement
			end
		]],
			{ name = "=f04_mutator", env = sharedEnvF04, resourceLimits = false }
		))()
		sert.eq(readerF04(-7), 7)
		mutatorF04(sharedEnvF04, {
			abs = function(x: number)
				return x * 100
			end,
		})
		sert.eq(readerF04(-7), -700)

		-- F05: live host setmetatable removal/replacement is observed by Tier-2/3 resolveLiveMetatable
		local f05Tbl: any = {}
		local f05LockedMt: any = {
			__metatable = "locked",
			__tostring = function()
				return "old-locked"
			end,
		}
		local f05NewMt: any = {
			__tostring = function()
				return "new-mt"
			end,
		}
		local f05Fn: any = assert(Ouro.load(
			[[
			return function(t, mt)
				if mt ~= nil then
					setmetatable(t, mt)
				end
				return tostring(t)
			end
		]],
			{ name = "=f05", instructionLimit = 10000 }
		))()
		sert.eq(f05Fn(f05Tbl, f05LockedMt), "old-locked")
		local f05Unlocked: any = {}
		local f05Mt1: any = {
			__tostring = function()
				return "mt1"
			end,
		}
		sert.eq(f05Fn(f05Unlocked, f05Mt1), "mt1")
		setmetatable(f05Unlocked, nil)
		expect(string.find(f05Fn(f05Unlocked, nil), "table:", 1, true) ~= nil, "cleared host metatable observed")
		setmetatable(f05Unlocked, f05NewMt)
		sert.eq(f05Fn(f05Unlocked, nil), "new-mt")

		-- F07: cold timeout does not abort prematurely during lazy submodule load
		local f07Fn = assert(Ouro.load("return 1 + 2", { name = "=f07", timeout = 0.05 }))
		sert.eq(f07Fn(), 3)

		-- F15: cross-line pair fusion does not misattribute throwing op's line to prior op's line
		local f15Src = table.concat({
			"local function boom(t)",
			"    local a = t.x",
			"    local b = a + nil",
			"    return b",
			"end",
			"return boom({ x = 5 })",
		}, "\n")
		local okF15, errF15 = pcall(assert(Ouro.load(f15Src, { name = "=f15", resourceLimits = false })))
		sert.eq(okF15, false)
		expect(
			string.find(tostring(errF15), "f15:3:", 1, true) ~= nil,
			"expected exact line 3, got: " .. tostring(errF15)
		)

		-- F16: (-0.0) ^ 0.5 returns +0.0 across Direct, Threaded, and Dispatch
		local f16Bc =
			assert(Parser.compile("return function(x) return x ^ 0.5 end", { optimizationLevel = 2 })) :: string
		for _, opts in
			{
				{ name = "=f16_direct", resourceLimits = false } :: any,
				{ name = "=f16_threaded", instructionLimit = 5000 } :: any,
				{ name = "=f16_dispatch", onLine = function() end, resourceLimits = false } :: any,
			}
		do
			local fn = assert(VM.loadBytecode(f16Bc, opts))()
			local z = fn(-0.0)
			sert.eq(z, 0)
			sert.eq(1 / z > 0, true)
		end

		-- Q04: Direct pcall (FASTPCALL & aliased directPcall) and xpcall propagate guarded Tier-2 budget aborts
		local guardedSpin = assert(Ouro.load("while true do end", { name = "=q04_spin", instructionLimit = 200 }))
		local directCaller = assert(Ouro.load(
			[[
			local spin = ...
			return {
				fast = function()
					local ok, err = pcall(spin)
					return ok, err
				end,
				multret = function()
					return pcall(spin)
				end,
				aliased = function()
					local p = pcall
					return p(spin)
				end,
				xp = function()
					local ranHandler = false
					local ok, err = xpcall(spin, function(e)
						ranHandler = true
						return e
					end)
					return ok, err, ranHandler
				end,
			}
		]],
			{ name = "=q04_direct", resourceLimits = false }
		))(guardedSpin)
		for _, key in { "fast", "multret", "aliased", "xp" } do
			VM.resetBudget(guardedSpin)
			local okQ04, errQ04 = pcall(directCaller[key])
			sert.eq(okQ04, false)
			expect(
				string.find(tostring(errQ04), "instruction limit exceeded", 1, true) ~= nil,
				"Q04 " .. key .. " must propagate budget abort, got: " .. tostring(errQ04)
			)
		end

		-- Q06: pairs(_G), next(_G), and rawget(_G, k) enumerate store entries on readOnly + inheritHost envs
		local q06Env = VM.createEnvironment({
			readOnly = true,
			inheritHost = true,
			globals = { alpha = 10, beta = 20 },
		})
		local q06Fn = assert(Ouro.load(
			[[
			local seen = {}
			for k, v in pairs(_G) do
				seen[k] = v
			end
			local nk = next(_G)
			return seen.alpha, seen.beta, rawget(_G, "alpha"), rawget(_G, "beta"), nk ~= nil
		]],
			{ name = "=q06", env = q06Env, resourceLimits = false }
		))
		local a06, b06, ra06, rb06, hasNext06 = q06Fn()
		sert.eq(a06, 10)
		sert.eq(b06, 20)
		sert.eq(ra06, 10)
		sert.eq(rb06, 20)
		sert.eq(hasNext06, true)
	end)

	test("exercises Direct literal fastcalls and explicit clean non-frozen env invalidation (Q02)", function()
		local fcSrc = [[
			local function exercise(x, y, z, s, b, t, mt, off, ...)
				local u = math.abs(x) + math.floor(x) + math.ceil(x) + math.sqrt(math.abs(x))
					+ math.sin(x) + math.cos(x) + math.tan(x) + math.exp(x * 0.1) + math.log(math.abs(x))
					+ math.round(x) + math.sign(x) + bit32.bnot(y)
				local bn = bit32.bxor(y, z) + bit32.band(y, z) + bit32.bor(y, z)
					+ bit32.lshift(y, 2) + bit32.rshift(y, 1) + bit32.arshift(y, 1)
					+ bit32.lrotate(y, 3) + bit32.rrotate(y, 3)
					+ bit32.bxor(y, 7) + bit32.band(y, 15) + bit32.bor(y, 8)
					+ bit32.lshift(y, z) + bit32.rshift(y, z) + bit32.arshift(y, z)
					+ bit32.lrotate(y, z) + bit32.rrotate(y, z)
					+ math.min(x, y) + math.max(x, y) + math.min(x, 10) + math.max(x, -10)
					+ math.pow(2, z) + math.atan2(x, y) + math.clamp(x, -5, 5)
					+ bit32.extract(y, 1, 3) + bit32.extract(y, 2)
					+ bit32.replace(y, 3, 1, 2) + bit32.replace(y, 1, 2)
				buffer.writeu8(b, off, 42)
				buffer.writeu16(b, off + 2, 1000)
				buffer.writeu32(b, off + 4, 123456)
				buffer.writef32(b, off + 8, 1.5)
				buffer.writef64(b, off + 16, 2.25)
				local br = buffer.readu8(b, off) + buffer.readu16(b, off + 2) + buffer.readu32(b, off + 4)
					+ buffer.readi32(b, off + 4) + buffer.readf32(b, off + 8) + buffer.readf64(b, off + 16)
					+ buffer.readi8(b, off) + buffer.readu8(b, 0) + buffer.readf64(b, 16)
				local v1 = vector.create(1, 2, 3)
				local v2 = vector.create(4, 5, 6)
				local vr = vector.dot(v1, v2) + vector.cross(v1, v2).z
					+ vector.magnitude(v1) + vector.normalize(v1).x
					+ vector.abs(vector.create(-1, 2, -3)).x + vector.min(v1, v2).y
					+ (if vector.lerp then vector.lerp(v1, v2, 0.5).x else 0)
				rawset(t, "k", 99)
				local tr = rawget(t, "k") + rawget(t, s) + rawlen(t)
				local eq = rawequal(t, t) and not rawequal(t, mt)
				local nt = table.create(4)
				table.insert(nt, 5)
				local ntLen = #nt
				table.clear(nt)
				local sm = setmetatable({}, mt)
				local gm = getmetatable(sm)
				local sr = string.len(s) + string.byte(s, 1) + string.byte(s, z)
					+ #string.char(65) + #string.sub(s, 1, 2) + #string.sub(s, 2) + #string.sub(s, z)
				local core = type(x) .. typeof(s) .. tostring(7) .. tostring(tonumber("12"))
				local aOk = assert(true)
				local selN, sel1 = select("#", ...), select(1, ...)
				local ok0 = pcall(function() return 1 end)
				local ok1, r1 = pcall(function(a) return a + 1 end, 4)
				local ok2, r2 = pcall(function(a, c) return a + c end, 4, 5)
				local ok3, r3 = pcall(function(a, c, d) return a + c + d end, 1, 2, 3)
				local okErr, errMsg = pcall(function() error("fast-err") end)
				-- DirectBlocks IDIV/IDIVK pairs and ARITH + SETUPVAL (single-upval and multi-upval)
				local idivAcc = (y * 3 // 2) + (y // 2 + z) + (y // z + 1)
				local uv1 = 10
				local uv2 = 20
				local function singleUv(d)
					uv1 = uv1 + d
					uv1 = uv1 - d
					uv1 = uv1 * 2
					uv1 = uv1 + 3
					uv1 = uv1 - 1
					uv1 = uv1 * d
					return uv1
				end
				local function dualUv(d)
					uv1 = uv1 + d
					uv2 = uv2 + d
					return uv1 + uv2
				end
				local uvSum = singleUv(z) + dualUv(1)
				return u, bn, br, vr, tr, eq, ntLen, #nt, gm == mt, sr, core, aOk, selN, sel1, ok0, ok1, r1, ok2, r2, ok3, r3, okErr, errMsg, idivAcc, uvSum
			end
			local function exerciseFallbacks(bad)
				local caught = 0
				local checks = {
					function() local r = math.abs(bad); return r end,
					function() local r = math.floor(bad); return r end,
					function() local r = math.ceil(bad); return r end,
					function() local r = math.sqrt(bad); return r end,
					function() local r = math.sin(bad); return r end,
					function() local r = math.cos(bad); return r end,
					function() local r = math.tan(bad); return r end,
					function() local r = math.exp(bad); return r end,
					function() local r = math.log(bad); return r end,
					function() local r = math.round(bad); return r end,
					function() local r = math.sign(bad); return r end,
					function() local r = bit32.bnot(bad); return r end,
					function() local r = bit32.bxor(bad, 1); return r end,
					function() local r = bit32.band(bad, 1); return r end,
					function() local r = bit32.bor(bad, 1); return r end,
					function() local r = bit32.lshift(bad, 1); return r end,
					function() local r = bit32.rshift(bad, 1); return r end,
					function() local r = bit32.arshift(bad, 1); return r end,
					function() local r = bit32.lrotate(bad, 1); return r end,
					function() local r = bit32.rrotate(bad, 1); return r end,
					function() local r = bit32.bxor(bad, bad); return r end,
					function() local r = bit32.band(bad, bad); return r end,
					function() local r = bit32.bor(bad, bad); return r end,
					function() local r = bit32.lshift(bad, bad); return r end,
					function() local r = bit32.rshift(bad, bad); return r end,
					function() local r = bit32.arshift(bad, bad); return r end,
					function() local r = bit32.lrotate(bad, bad); return r end,
					function() local r = bit32.rrotate(bad, bad); return r end,
					function() local r = math.min(bad, 1); return r end,
					function() local r = math.max(bad, 1); return r end,
					function() local r = math.min(bad, bad); return r end,
					function() local r = math.max(bad, bad); return r end,
					function() local r = math.pow(bad, bad); return r end,
					function() local r = math.atan2(bad, bad); return r end,
					function() local r = math.clamp(bad, 0, 1); return r end,
					function() local r = buffer.readu8(bad, bad); return r end,
					function() local r = buffer.readu16(bad, bad); return r end,
					function() local r = buffer.readu32(bad, bad); return r end,
					function() local r = buffer.readi32(bad, bad); return r end,
					function() local r = buffer.readf32(bad, bad); return r end,
					function() local r = buffer.readf64(bad, bad); return r end,
					function() local r = buffer.readi8(bad, bad); return r end,
					function() buffer.writeu8(bad, 0, 1) end,
					function() buffer.writeu16(bad, 0, 1) end,
					function() buffer.writeu32(bad, 0, 1) end,
					function() buffer.writef32(bad, 0, 1) end,
					function() buffer.writef64(bad, 0, 1) end,
					function() local r = vector.dot(bad, bad); return r end,
					function() local r = vector.cross(bad, bad); return r end,
					function() local r = vector.magnitude(bad); return r end,
					function() local r = vector.normalize(bad); return r end,
					function() local r = vector.create(bad, 1, 2); return r end,
					function() local r = string.char(bad); return r end,
					function() local r = string.sub(bad, 1, 2); return r end,
					function() local r = string.sub(bad, 1); return r end,
					function() local r = string.sub(bad, bad); return r end,
					function() local r = rawlen(bad); return r end,
					function() local r = rawget(bad, "x"); return r end,
					function() local r = rawget(bad, bad); return r end,
					function() rawset(bad, "x", 1) end,
					function() table.clear(bad) end,
					function() table.insert(bad, 1) end,
					function() local r = table.create(bad); return r end,
					function() local r = setmetatable(bad, {}); return r end,
					function() local r = getmetatable(123); return r end,
					function() local r = string.len(123); return r end,
					function() local r = tonumber({}); return r end,
					function() local r = assert(false); return r end,
				}
				-- Also exercise recursive void (0..3 params) and 4-param ret1 stack pooling (freeHead)
				local recAcc = 0
				local function v0()
					if recAcc < 3 then recAcc += 1; v0() end
				end
				local function v1(n)
					if n > 0 then v1(n - 1) end
				end
				local function v2(n, a)
					if n > 0 then v2(n - 1, a + 1) end
				end
				local function v3(n, a, b)
					if n > 0 then v3(n - 1, a + 1, b + 1) end
				end
				local function r4(n, a, b, c)
					if n <= 0 then return a + b + c end
					return r4(n - 1, a + 1, b, c)
				end
				local function r0()
					if recAcc < 8 then recAcc += 1; return r0() end
					return recAcc
				end
				for _ = 1, 2 do
					recAcc = 0; v0()
					v1(3); v2(3, 1); v3(3, 1, 2)
					local _ = r4(3, 1, 2, 3)
					recAcc = 0; local _ = r0()
				end
				-- DirectBlocks IDIV/MODK + ARITH+SETUPVAL + non-chaining GETUPVAL/SETUPVAL before loop latch
				local uvA, uvB = 1, 2
				local function uvLoop(n, divV)
					local acc = 0
					for i = 1, n do
						local d1 = (i // 2) + acc
						local d2 = (i // divV) + d1
						local d3 = (i % 5) - 1
						local d4 = 10 - (i % 5)
						local d5 = (i * 3) // 2
						acc = d2 + d3 + d4 + d5
						uvA = uvA + i
						uvA = uvA - 1
						uvA = uvA * 2
						uvA = uvA + 3
						uvA = uvA - divV
						uvA = uvA * divV
						uvB = uvB + uvA
					end
					local m1, m2 = math.frexp(4.0)
					local i1, i2 = math.modf(4.5)
					pcall(function() return 1 end)
					return acc + uvA + uvB + m1 + m2 + i1 + i2
				end
				local _ = uvLoop(4, 2)
				for i = 1, #checks do
					local ok = pcall(checks[i])
					if not ok then
						caught += 1
					end
				end
				return caught
			end
			return exercise, exerciseFallbacks
		]]
		local fcBc = assert(Parser.compile(fcSrc, { optimizationLevel = 2 })) :: string
		for _, envArg in { nil :: any, VM.createEnvironment() } do
			local fn, fbFn = assert(VM.loadBytecode(fcBc, { name = "=fc_all", env = envArg, resourceLimits = false }))()
			local buf = buffer.create(32)
			local tbl: { [any]: any } = { abcd = 7, 10, 20 }
			local mt = {}
			local u, bn, br, vr, tr, eq, ntLen, ntCleared, gmEq, sr, core, aOk, selN, sel1, ok0, ok1, r1, ok2, r2, ok3, r3, okErr, errMsg, idivAcc, uvSum =
				fn(-2.5, 13, 2, "abcd", buf, tbl, mt, 0, "v1", "v2")
			sert.eq(type(u), "number")
			sert.eq(type(bn), "number")
			sert.eq(br > 200000, true)
			sert.eq(type(vr), "number")
			sert.eq(tr, 108)
			sert.eq(eq, true)
			sert.eq(ntLen, 1)
			sert.eq(ntCleared, 0)
			sert.eq(gmEq, true)
			sert.eq(sr > 200, true)
			sert.eq(core, "numberstring712")
			sert.eq(aOk, true)
			sert.eq(selN, 2)
			sert.eq(sel1, "v1")
			sert.eq(ok0, true)
			sert.eq(ok1, true)
			sert.eq(r1, 5)
			sert.eq(ok2, true)
			sert.eq(r2, 9)
			sert.eq(ok3, true)
			sert.eq(r3, 6)
			sert.eq(okErr, false)
			expect(string.find(tostring(errMsg), "fast-err", 1, true) ~= nil, "FASTPCALL error captured")
			sert.eq(idivAcc, 34)
			sert.eq(uvSum, 110)
			expect(fbFn("not-a-number") >= 60, "expected fastcall fallbacks to throw")
		end

		-- Q02 external host mutation on non-frozen clean env immediately invalidates fastcalls & FASTPCALL
		local mutEnv = VM.createEnvironment()
		local mutFn = assert(Ouro.load(
			[[
			return function(x)
				local ok, v = pcall(function() return math.abs(x) + bit32.bxor(x, 3) end)
				return ok, v
			end
		]],
			{ name = "=q02_mut", env = mutEnv, resourceLimits = false }
		))()
		local okA, valA = mutFn(5)
		sert.eq(okA, true)
		sert.eq(valA, 5 + bit32.bxor(5, 3))
		mutEnv.math = {
			abs = function(n: number)
				return n * 10
			end,
		}
		local okB, valB = mutFn(5)
		sert.eq(okB, true)
		sert.eq(valB, 50 + bit32.bxor(5, 3))
		mutEnv.bit32 = {
			bxor = function(n: number, m: number)
				return n + m
			end,
		}
		local okC, valC = mutFn(5)
		sert.eq(okC, true)
		sert.eq(valC, 50 + 8)
		mutEnv.pcall = function(_f: any)
			return false, "custom-pcall"
		end
		local okD, valD = mutFn(5)
		sert.eq(okD, false)
		sert.eq(valD, "custom-pcall")

		-- Exercise Tier-3 Dispatch (onLine) opcode matrix + DUPCLOSURE cache paths (Q05)
		local dispSrc = [[
			local topA, topB = ...
			local topMut = topA
			local function mkClosures()
				local function fConst() return topA, topB end
				local function fMut() topMut += 1; return topMut end
				local function fWrap()
					local function fNested() return topA end
					local function fNestedMut() return topMut end
					return fNested, fNestedMut
				end
				local n1, n2 = fWrap()
				return fConst, fMut, n1, n2
			end
			local a1, a2, a3, a4 = mkClosures()
			local b1, b2, b3, b4 = mkClosures()
			local tEmpty = {}
			local tArr = { 1, 2, 3, 4 }
			local tMap = { a = 1, b = 2, c = 3 }
			local tMix = { 10, 20, x = 30 }
			local s = "x" .. tostring(a1()) .. tostring(b2()) .. tostring(a3()) .. tostring(a4())
			local sum = 0
			for i = 1, #tArr do sum += tArr[i] end
			for _, v in pairs(tMap) do sum += v end
			for i, v in ipairs(tArr) do sum += i * v end
			local nilVal = nil
			local bVal = (sum > 0)
			-- Also call an unguarded Tier-2 module from inside Dispatch (hits Dispatch non-guarded paths)
			local innerFn = topB
			local innerRes = if type(innerFn) == "function" then innerFn(4) else 0
			return sum + #s + #tEmpty + tMix.x + (if nilVal == nil and bVal then 1 else 0) + b1() + b3() + b4() + a2() + innerRes
		]]
		local lineHits = 0
		local unguardedInner = assert(Ouro.load(
			[[
			return function(n)
				local t0 = {}
				local t1 = { 1, 2, 3 }
				local t2 = { a = n, b = n + 1 }
				local x = n + 1
				local y = x * 2
				local z = y - 1
				local acc = 0
				for i = 1, #t1 do acc += t1[i] end
				for _, v in pairs(t2) do if type(v) == "number" then acc += v end end
				local okP, rP = pcall(function(v) return v + 1 end, z)
				local s = "a" .. tostring(n) .. tostring(okP) .. tostring(rP)
				local g = math.abs(-n)
				local unk = rawget(t2, "missing")
				local fallbackG = _G.not_present_global
				return #t0 + #t1 + t2.a + t2.b + y + acc + #s + g + (if unk == nil and fallbackG == nil then 1 else 0)
			end
		]],
			{
				name = "=disp_inner_unguarded",
				env = VM.createEnvironment({ inheritHost = true }),
				resourceLimits = false,
			}
		))()
		local dispFn = assert(Ouro.load(dispSrc, {
			name = "=disp_matrix",
			compile = { optimizationLevel = 2 },
			onLine = function()
				lineHits += 1
			end,
			resourceLimits = false,
		}))
		local dispRes = dispFn(5, unguardedInner)
		expect(type(dispRes) == "number" and dispRes > 50, "Dispatch matrix computes valid sum")
		expect(lineHits > 10, "onLine hook fired under Tier-3 Dispatch")

		-- Separate Direct module for coroutine + FASTPCALL + error(msg, 2) + multi-var generic for
		local coDirectFn = assert(Ouro.load(
			[[
			local coPc = coroutine.create(function()
				local a, b = 10, 20
				local function cap2() a += 1; b += 1; return a + b end
				local okP1, rP1 = pcall(cap2)
				local okP2, eP2 = pcall(function() error("lvl2-err", 2) end)
				local function gen3(_s, i)
					if i < 2 then return i + 1, i + 10, i + 100 end
					return nil
				end
				local gsum = 0
				for k, v1, v2 in gen3, nil, 0 do
					gsum += k + v1 + v2
				end
				return okP1, rP1, okP2, eP2, gsum
			end)
			return coroutine.resume(coPc)
		]],
			{ name = "=co_direct_fc", resourceLimits = false }
		))
		local cOk, p1Ok, p1Val, p2Ok, p2Err, gSum = coDirectFn()
		sert.eq(cOk, true)
		sert.eq(p1Ok, true)
		sert.eq(p1Val, 32)
		sert.eq(p2Ok, false)
		sert.eq(p2Err, "lvl2-err")
		sert.eq(gSum, 225)

		-- 3-level GETIMPORT on mutable custom env + deep (>=32) directPcall error path
		local deepEnv = VM.createEnvironment({ globals = { a = { b = { c = 7 } } } })
		local deepFn = assert(Ouro.load(
			[[
			local function nest(n)
				if n <= 0 then
					return pcall(function() error("deep-boom") end)
				end
				return pcall(nest, n - 1)
			end
			local ok, r = nest(33)
			return a.b.c, ok, r
		]],
			{ name = "=deep_pc_imp", env = deepEnv, resourceLimits = false }
		))
		local impVal, deepOk = deepFn()
		sert.eq(impVal, 7)
		sert.eq(deepOk, true)

		-- Entry-verified envNoEscape invalidation (PURE_ENV_MT.__newindex, rawset/math swap, escaped table arg)
		-- plus singleUnboxedUpval, host-driven while loops, and NAMECALL+MOVE string/table dispatch.
		local env1 = VM.createEnvironment()
		local fn1 = assert(Ouro.load(
			[[
			return function(x)
				local s = 0
				local i = 1
				while i <= x do
					s += math.abs(-i)
					i += 1
				end
				local str = "hello"
				local b = str:byte(2)
				return s, b
			end
		]],
			{ name = "=env_inval1", env = env1, resourceLimits = false }
		))()
		local s1, b1 = fn1(4)
		sert.eq(s1, 10)
		sert.eq(b1, string.byte("hello", 2))
		-- Swap env1.math (raw key) between calls -> caught by entryRootChecks
		env1.math = {
			abs = function(_v: number)
				return 100
			end,
		}
		local s2 = fn1(3)
		sert.eq(s2, 300)

		-- Swap env2.pcall via __newindex -> caught by PURE_ENV_MT.__newindex
		local env2 = VM.createEnvironment()
		local fn2 = assert(Ouro.load(
			[[
			return function()
				local ok, v = pcall(function() return 42 end)
				return ok, v
			end
		]],
			{ name = "=env_inval2", env = env2, resourceLimits = false }
		))()
		local ok2a, v2a = fn2()
		sert.eq(ok2a, true)
		sert.eq(v2a, 42)
		env2.pcall = function(_f: any)
			return false, "override"
		end
		local ok2b, v2b = fn2()
		sert.eq(ok2b, false)
		sert.eq(v2b, "override")

		-- Escaped env passed inside table arg -> directEnvEscaped catches mid-call mutation
		local env3 = VM.createEnvironment()
		local fn3 = assert(Ouro.load(
			[[
			return function(box)
				if box then
					box.e.math = { abs = function() return 77 end }
				end
				return math.abs(-5)
			end
		]],
			{ name = "=env_inval3", env = env3, resourceLimits = false }
		))()
		sert.eq(fn3(nil), 5)
		sert.eq(fn3({ e = env3 }), 77)

		-- singleUnboxedUpval: immutable 1-upval closure (call, return, branch, nested capture) + recursive self-capture
		local fnUv = assert(Ouro.load(
			[[
			local function make(k)
				local function get() return k end
				local function isZero() return k == 0 end
				local function callFn(f)
					local function run() return f() end
					return run()
				end
				local function nest()
					return function(x) return k + x end
				end
				local function rec(n)
					if n <= 0 then return 0 end
					return rec(n - 1) + 1
				end
				return get(), isZero(), callFn(function() return k * 2 end), nest()(5), rec(4)
			end
			return make(7)
		]],
			{ name = "=single_unboxed_uv", resourceLimits = false }
		))
		local uv1, uv2, uv3, uv4, uv5 = fnUv()
		sert.eq(uv1, 7)
		sert.eq(uv2, false)
		sert.eq(uv3, 14)
		sert.eq(uv4, 12)
		sert.eq(uv5, 4)

		-- Nested while-in-for and for-in-while with continue/break/return
		local fnLoops = assert(Ouro.load(
			[[
			local sum = 0
			for i = 1, 5 do
				local j = 0
				while j < 5 do
					j += 1
					if j == 2 then continue end
					if j == 4 then break end
					sum += i * 10 + j
				end
			end
			local k = 0
			while k < 3 do
				k += 1
				for m = 1, 2 do
					sum += m
				end
			end
			return sum
		]],
			{ name = "=nested_while_for", resourceLimits = false }
		))
		sert.eq(fnLoops(), 300 + 20 + 9)

		-- Exercise Direct literal fastcalls (dynamic args so -O2 does not constant-fold),
		-- xpcall inside coroutines, coroutine.wrap error, and DirectBlocks fusions
		local fnCov = assert(Ouro.load(
			[[
			return function(x, y, z)
				local s = math.abs(-x) + math.floor(x) + math.ceil(x) + math.sqrt(x)
					+ math.round(x) + math.sign(-x) + math.sin(x) + math.cos(x)
					+ math.tan(x) + math.exp(y * 0.1) + math.log(x) + math.deg(x) + math.rad(x)
				s += math.min(x, y) + math.max(x, y) + math.fmod(x, y) + math.pow(y, z) + math.clamp(x, 0, y)
				s += bit32.band(y, z) + bit32.bor(y, z) + bit32.bxor(y, z) + bit32.bnot(y)
					+ bit32.lshift(y, z) + bit32.rshift(y, z) + bit32.arshift(y, z)
					+ bit32.lrotate(y, z) + bit32.rrotate(y, z) + bit32.extract(y, 0, 2)
				local b = buffer.create(32)
				local o0, o2, o4, o8, o16 = z - 3, z - 1, z + 1, z + 5, z + 13
				buffer.writeu8(b, o0, y); buffer.writeu16(b, o2, y); buffer.writeu32(b, o4, y)
				buffer.writef32(b, o8, x); buffer.writef64(b, o16, x)
				s += buffer.readu8(b, o0) + buffer.readu16(b, o2) + buffer.readu32(b, o4)
					+ buffer.readi32(b, o4) + buffer.readf32(b, o8) + buffer.readf64(b, o16)
				s += buffer.readu8(b, 0) + buffer.readu16(b, 2) + buffer.readu32(b, 4)
					+ buffer.readi32(b, 4) + buffer.readf32(b, 8) + buffer.readf64(b, 16)
				s += buffer.readi8(b, o0) + buffer.readi16(b, o2) + buffer.readi8(b, 0) + buffer.readi16(b, 2)
				s += bit32.countlz(y) + bit32.countrz(y) + bit32.byteswap(y) + math.atan2(x, y) + math.ldexp(x, 1)
				local v1 = vector.create(x, y, z)
				local v2 = vector.create(1, 2, 3)
				local vn = vector.normalize(v1)
				local vl = vector.lerp(v1, v2, 0.5)
				s += vector.dot(vn, vl) + vector.magnitude(vector.cross(v1, v2))

				-- DirectBlocks IDIV/MODK + ARITH+SETUPVAL (both single-upval and 2-upval)
				local u1, u2 = 10, 20
				local function uvOps(a, c)
					local d0 = (a * 3) // 2
					local d1 = (a // 3) + c
					local d2 = (a // c) + c
					local m1 = (a % 5) - c
					u1 = u1 - c
					u1 = u1 * 2
					u2 = u2 * c
					u2 = u2 - 3
					u2 = u2 + 1
					return d0 + d1 + d2 + m1 + u1 + u2
				end
				s += uvOps(13, y)

				-- DirectBlocks LOADN + JUMPIF comparisons & GETUPVAL+JUMPXEQK (2-upval)
				local cmpSum = 0
				local function checkCmp(n)
					if n < 3 then cmpSum += 1 end
					if n <= 3 then cmpSum += 1 end
					if n > 4 then cmpSum += 1 end
					if n >= 5 then cmpSum += 1 end
					if u2 == 0 then cmpSum += 1 end
					return cmpSum
				end
				for i = 1, 6 do
					checkCmp(i)
				end
				s += cmpSum

				-- xpcall inside coroutine + coroutine.wrap error
				local coX = coroutine.create(function()
					local ok1, v1r = xpcall(function() return 11 end, function(e) return e end)
					local ok2, v2r = xpcall(function() error("xco-boom", 0) end, function(e) return "h:" .. e end)
					return ok1, v1r, ok2, v2r
				end)
				local cok, xok1, xv1, xok2, xv2 = coroutine.resume(coX)
				local wErrFn = coroutine.wrap(function() error("wrap-boom", 0) end)
				local wok, werr = pcall(wErrFn)

				-- Recursive pool reuse (freeHead) across 0..4 params (void & ret1) + 4-var generic for
				local recAcc = 0
				local function r0() if recAcc < 3 then recAcc += 1; r0() end end
				local function r1(a) if a > 0 then recAcc += a; r1(a - 1) end end
				local function r2(a, b) if a > 0 then recAcc += b; r2(a - 1, b) end end
				local function r3(a, b, c) if a > 0 then recAcc += b + c; r3(a - 1, b, c) end end
				local function r4(a, b, c, d) if a <= 0 then return 0 end return b + c + d + r4(a - 1, b, c, d) end
				r0(); r1(3); r2(3, 1); r3(3, 1, 2); s += recAcc + r4(3, 1, 2, 3)
				recAcc = 0
				r0(); r1(3); r2(3, 1); r3(3, 1, 2); s += recAcc + r4(3, 1, 2, 3)

				local function gen4(_st, i)
					if i < 2 then return i + 1, i + 2, i + 3, i + 4 end
					return nil
				end
				for a4, b4, c4, d4 in gen4, nil, 0 do
					s += a4 + b4 + c4 + d4
				end
				return s, cok, xok1, xv1, xok2, xv2, wok, werr
			end
		]],
			{ name = "=direct_cov_ext", resourceLimits = false }
		))()
		local covS, cok, xok1, xv1, xok2, xv2, wok, werr = fnCov(2.5, 4, 3)
		sert.gt(covS, 0)
		sert.eq(cok, true)
		sert.eq(xok1, true)
		sert.eq(xv1, 11)
		sert.eq(xok2, false)
		sert.eq(xv2, "h:xco-boom")
		sert.eq(wok, false)
		sert.ok(string.find(tostring(werr), "wrap-boom", 1, true) ~= nil)

		-- Verify identical results under Tier-2 Threaded (instructionLimit) and Tier-3 Dispatch (onLine)
		local fnCovSrc = [[
			return function(x, y, z)
				local s = math.abs(-x) + math.floor(x) + math.ceil(x) + math.sqrt(x)
					+ math.round(x) + math.sign(-x) + math.sin(x) + math.cos(x)
					+ math.tan(x) + math.exp(y * 0.1) + math.log(x) + math.deg(x) + math.rad(x)
				s += math.min(x, y) + math.max(x, y) + math.fmod(x, y) + math.pow(y, z) + math.clamp(x, 0, y)
				s += bit32.band(y, z) + bit32.bor(y, z) + bit32.bxor(y, z) + bit32.bnot(y)
					+ bit32.lshift(y, z) + bit32.rshift(y, z) + bit32.arshift(y, z)
					+ bit32.lrotate(y, z) + bit32.rrotate(y, z) + bit32.extract(y, 0, 2)
					+ bit32.countlz(y) + bit32.countrz(y) + bit32.byteswap(y)
					+ math.atan2(x, y) + math.ldexp(x, 1)
				local b = buffer.create(32)
				local o0, o2, o4, o8, o16 = z - 3, z - 1, z + 1, z + 5, z + 13
				buffer.writeu8(b, o0, y); buffer.writeu16(b, o2, y); buffer.writeu32(b, o4, y)
				buffer.writef32(b, o8, x); buffer.writef64(b, o16, x)
				s += buffer.readu8(b, o0) + buffer.readu16(b, o2) + buffer.readu32(b, o4)
					+ buffer.readi32(b, o4) + buffer.readf32(b, o8) + buffer.readf64(b, o16)
					+ buffer.readi8(b, o0) + buffer.readi16(b, o2)
				local v1 = vector.create(x, y, z)
				local v2 = vector.create(1, 2, 3)
				s += vector.dot(vector.normalize(v1), vector.lerp(v1, v2, 0.5))
					+ vector.magnitude(vector.cross(v1, v2))
				return math.floor(s)
			end
		]]
		local tDirect = assert(
			Ouro.load(fnCovSrc, { name = "=cov_t1", resourceLimits = false, compile = { optimizationLevel = 2 } })
		)()(2.5, 4, 3)
		local tThreaded = assert(
			Ouro.load(fnCovSrc, { name = "=cov_t2", instructionLimit = 100000, compile = { optimizationLevel = 2 } })
		)()(2.5, 4, 3)
		local tDispatch = assert(
			Ouro.load(fnCovSrc, { name = "=cov_t3", onLine = function() end, compile = { optimizationLevel = 2 } })
		)()(2.5, 4, 3)
		sert.eq(tThreaded, tDirect)
		sert.eq(tDispatch, tDirect)

		-- Exercise ThreadedCold LBF_TABLE_CREATE + SETLIST slow path + Direct PURE_UNARY/BINARY & non-chaining JUMPIF*
		local fnTc = assert(Ouro.load(
			[[
			return function(n)
				local t = table.create(n)
				local ok, err = pcall(function() return { 1, 2, 3, 4, 5 } end)
				return #t, ok, err
			end
		]],
			{
				name = "=tc_cov",
				instructionLimit = 100000,
				resourceLimits = { maxTableSize = 3 },
				compile = { optimizationLevel = 2 },
			}
		))()
		local tcLen, tcOk = fnTc(2)
		sert.eq(tcLen, 0)
		sert.eq(tcOk, false)
		local fnTcNoRl = assert(Ouro.load("return function(n) return #table.create(n) end", {
			name = "=tc_cov2",
			instructionLimit = 100000,
			resourceLimits = false,
			compile = { optimizationLevel = 2 },
		}))()
		sert.eq(fnTcNoRl(4), 0)

		local fnDeepChain = assert(Ouro.load(
			[[
			return function(a, b, f)
				local d = a * 0.1
				local s = math.asin(d) + math.acos(d) + math.atan(a) + math.sinh(d) + math.cosh(d) + math.tanh(d) + math.log10(a + 1)
				if bit32.btest(b, a) then s += 1 end
				local r = 0
				if f then
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b
				end
				if a == b then
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b
				end
				if a ~= b then
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b
				end
				if a < b then
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b
				end
				if a <= b then
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b
				end
				if not f then
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b; r += a; r += b; r += a; r += b
					r += a; r += b; r += a; r += b
				end
				return s + r
			end
		]],
			{ name = "=dc_chain_cov", resourceLimits = false, compile = { optimizationLevel = 2 } }
		))()
		sert.gt(fnDeepChain(2, 3, true), 0)
		sert.gt(fnDeepChain(3, 3, false), 0)
		sert.gt(fnDeepChain(4, 3, false), 0)

		-- Exercise DirectBlocks missingMethod (0..3 args + NAMECALL+MOVE), GETUPVAL+CALL (1/2-upval mut/immut void/ret1),
		-- and PURE_ENV_MT.__newindex host-taint path
		local envTaint = VM.createEnvironment()
		envTaint.hostPrint = envTaint.print
		local fnMiscCov = assert(Ouro.load(
			[[
			local t = {}
			local ok0 = pcall(function() return t:m0() end)
			local ok1 = pcall(function() return t:m1(1) end)
			local ok2 = pcall(function() return t:m2(1, 2) end)
			local ok3 = pcall(function() return t:m3(1, 2, 3) end)
			local okS = pcall(function() local s = "abc"; local i = 1; return s:nope(i) end)
			local a, b = function() return 5 end, function() return 6 end
			local function mutSingle()
				local r = a()
				a = function() return 7 end
				return r + a()
			end
			local function mutSingleVoid()
				a()
				a = function() return 8 end
			end
			local function mutPair()
				local r = a() + b()
				a = b
				return r
			end
			local function mutPairVoid()
				a()
				b()
				b = a
			end
			mutSingleVoid()
			mutPairVoid()
			local v1 = mutSingle()
			local v2 = mutPair()
			return ok0, ok1, ok2, ok3, okS, v1, v2
		]],
			{ name = "=misc_db_cov", resourceLimits = false }
		))
		local m0, m1, m2, m3, mS, mv1, mv2 = fnMiscCov()
		sert.eq(m0, false)
		sert.eq(m1, false)
		sert.eq(m2, false)
		sert.eq(m3, false)
		sert.eq(mS, false)
		sert.gt(mv1 + mv2, 0)

		-- mutatesStdRoot on owned env (exercises Direct policyEpoch fastcall guard) + non-clean GETGLOBAL
		local fnMutOwned = assert(Ouro.load(
			[[
			local function f(x) return math.abs(x) end
			local a = f(-9)
			print = print
			return a
		]],
			{ name = "=mut_owned", resourceLimits = false }
		))
		sert.eq(fnMutOwned(), 9)

		-- 4-param ret1 + multi-upval + non-chaining GETUPVAL/NEWCLOSURE on mutable env
		local envCustom = setmetatable({ gVal = 5 }, { __index = VM.createEnvironment() })
		local fnCust = assert(Ouro.load(
			[[
			local k = 3
			local m = 4
			local function f1() return k end
			local function f2() m += 1; return m end
			local function f3()
				local h = function() return k end
				return h()
			end
			return gVal + f1() + f2() + f3()
		]],
			{ name = "=custom_cov", env = envCustom, resourceLimits = false }
		))
		sert.eq(fnCust(), 16)

		-- Exercise TypeParser discardTypes pack/union/error paths + ResourceLimits format/pack/gsub/mem paths
		local tpOk = Ouro.compile(
			"local function f(): ...number return 1 end; local x: number | string = 1; return f(), x",
			{ optimizationLevel = 1 }
		)
		sert.ok(tpOk ~= nil)
		Ouro.compile("local x: number... = 1", { optimizationLevel = 1 })
		Ouro.compile("local f: (a: number,) -> () = nil", { optimizationLevel = 1 })
		Ouro.compile("local f: <T> -> () = nil", { optimizationLevel = 1 })

		local fnRlCov = assert(Ouro.load(
			[[
			local g = string.gsub("abc", "a", "x", 1)
			local f = string.format("%* %* %* %* %% %d", 123, true, nil, {}, 7)
			local p = string.pack("I4", 42)
			local okP = pcall(table.pack, 1, 2, 3, 4)
			return #g + #f + #p, okP
		]],
			{
				name = "=rl_cov",
				resourceLimits = {
					maxStringLength = 100,
					maxTableSize = 3,
					maxMemoryBytes = 1000,
					maxPatternSteps = 1000,
				},
			}
		))
		local rlN, rlOkP = fnRlCov()
		sert.gt(rlN, 0)
		sert.eq(rlOkP, false)
		local fnRlMem = assert(
			Ouro.load("return buffer.create(2000)", { name = "=rl_mem", resourceLimits = { maxMemoryBytes = 1000 } })
		)
		sert.eq(pcall(fnRlMem), false)

		local envG = VM.createEnvironment()
		local fnGuardedNewIdx = assert(Ouro.load(
			[[
			local proxy = setmetatable({}, { __newindex = _G })
			proxy.print = print
			return proxy
		]],
			{ name = "=dg_newidx", env = envG, instructionLimit = 10000 }
		))
		sert.ok(type(fnGuardedNewIdx()) == "table")

		-- Loader / Parser / CompilerBuiltins / Fastcalls / Threaded edge-path validation
		local bc1 = assert(Ouro.compile("return 1"))
		local pm1 = assert(Ouro.Bytecode.deserialize(bc1))
		local noopDec = function(s: string)
			return s
		end
		sert.eq(pcall(VM.loadProto :: any, pm1, { mode = "text" }), false)
		sert.eq(pcall(VM.loadProto :: any, pm1, { decoder = noopDec }), false)
		sert.eq(pcall(VM.loadProto :: any, pm1, { compile = {} }), false)
		sert.eq(pcall(VM.loadBytecode :: any, bc1, { mode = "text" }), false)
		sert.eq(pcall(VM.loadBytecode :: any, bc1, { compile = {} }), false)
		sert.eq(pcall(Ouro.load :: any, pm1, { decoder = noopDec }), false)
		sert.eq(pcall(Ouro.load :: any, "return 1", { decoder = noopDec }), false)
		sert.eq(pcall(Ouro.parse :: any, "return 1", { errorLimit = -1 }), false)
		local pCtx = Ouro.newContext()
		sert.eq(pcall(pCtx.parse :: any, pCtx, 123), false)
		sert.eq(pcall(pCtx.parse :: any, {}, "return 1"), false)
		sert.ok(Ouro.compile("return function(x) return math.abs(x) end", { disabledBuiltins = { "math.abs" } }) ~= nil)

		local fnFcT = assert(Ouro.load(
			[[
			return function(n, s, e)
				local c = string.char(n)
				local sub = string.sub(s, 1, e)
				local t = { 1, 2 }
				table.clear(t)
				local okFrz = pcall(table.clear, table.freeze({ 1 }))
				local function rec(k) return rec(k + 1) + 1 end
				local okRec = pcall(rec, 0)
				return c, sub, #t, okFrz, okRec
			end
		]],
			{
				name = "=fc_t_cov",
				instructionLimit = 200000,
				resourceLimits = false,
				compile = { optimizationLevel = 2 },
			}
		))()
		local fcC, fcSub, fcLen, fcFrz, fcRec = fnFcT(65, "abcdef", -2.5)
		sert.eq(fcC, "A")
		sert.eq(fcSub, "abcde")
		sert.eq(fcLen, 0)
		sert.eq(fcFrz, false)
		sert.eq(fcRec, false)

		-- Direct NAMECALL missing-method errors (1..4 args, nrets == 1) & typeInfoLevel=1 type-annotation paths
		local fnMissingMc = assert(Ouro.load(
			[[
			local function f0(o) local r = o:nope0(); return r + 1 end
			local function f1(o, a) local r = o:nope1(a); return r + 1 end
			local function f2(o, a, b) local r = o:nope2(a, b); return r + 1 end
			local function f3(o, a, b, c) local r = o:nope3(a, b, c); return r + 1 end
			return function(o, okObj)
				local a1, a2, a3 = 1, 2, 3
				local ok0 = pcall(f0, o)
				local ok1 = pcall(f1, o, a1)
				local ok2 = pcall(f2, o, a1, a2)
				local ok3 = pcall(f3, o, a1, a2, a3)
				local v0 = okObj:ok0()
				local v1 = okObj:ok1(a1)
				local v2 = okObj:ok2(a1, a2)
				local v3 = okObj:ok3(a1, a2, a3)
				return ok0, ok1, ok2, ok3, v0 + v1 + v2 + v3
			end
		]],
			{ name = "=mc_miss", compile = { optimizationLevel = 2 } }
		))()
		local okObj = {
			ok0 = function()
				return 1
			end,
			ok1 = function(_, x: number)
				return x
			end,
			ok2 = function(_, x: number, y: number)
				return x + y
			end,
			ok3 = function(_, x: number, y: number, z: number)
				return x + y + z
			end,
		}
		local mc0, mc1, mc2, mc3, mcSum = fnMissingMc({}, okObj)
		sert.eq(mc0, false)
		sert.eq(mc1, false)
		sert.eq(mc2, false)
		sert.eq(mc3, false)
		sert.eq(mcSum, 11)

		sert.ok(Ouro.compile(
			[[
			type P<T...> = (number, ...string) -> (T...)
			type U = (number?) | string
			type I = { a: number } & { b: string }
			local function f<T>(x: ((number))?, ...: string): (...boolean)
				local y: (number) = 1
				return y == 1
			end
			return f(1, "a")
		]],
			{ typeInfoLevel = 1 }
		) ~= nil)
		sert.eq((Ouro.compile("local x: number... = 1", { typeInfoLevel = 1 })), nil)
		sert.eq((Ouro.compile("local x: number | string & boolean = 1", { typeInfoLevel = 1 })), nil)
		sert.eq((Ouro.compile("local x: number | number | number | number = 1", {
			typeInfoLevel = 1,
			parse = { typeLengthLimit = 2 },
		})), nil)

		local envHost = VM.createEnvironment()
		local hostCb = function(x: number, y: number)
			return x + y
		end
		envHost.cb = hostCb
		local fnGuardedHost = assert(Ouro.load(
			[[
			local function pack(...) return ... end
			local ok, r = pcall(cb, pack(4, 5))
			local i = 0
			repeat i += 1 until i >= 40
			_G.cb2 = cb
			return ok, r, i
		]],
			{ name = "=gd_host", env = envHost, instructionLimit = 50000 }
		))
		local ghOk, ghRes, ghI = fnGuardedHost()
		sert.eq(ghOk, true)
		sert.eq(ghRes, 9)
		sert.eq(ghI, 40)
		local fnGuardedBudget = assert(Ouro.load(
			[[
			local i = 0
			repeat
				i += 1
				local done = i >= 100000
			until done
			return i
		]],
			{ name = "=gd_bgt", instructionLimit = 200 }
		))
		sert.eq(pcall(fnGuardedBudget), false)
		local fnGuardedJumpIf = assert(Ouro.load(
			[[
			local i = 0
			repeat
				i += 1
				local go = i < 20
			until not go
			local j = 0
			repeat
				j += 1
				local done = j >= 20
			until done
			return i, j
		]],
			{ name = "=gd_jif", instructionLimit = 50000 }
		))
		local gjI, gjJ = fnGuardedJumpIf()
		sert.eq(gjI, 20)
		sert.eq(gjJ, 20)

		-- Exercise DirectCallFast (pcall/resume/yield), multi-arg string.char, lifted while headers, fixedRet2, and load/move fusions
		local fnDirectFast = assert(Ouro.load(
			[[
			return function()
				local c1 = string.char(65)
				local c2 = string.char(65, 66)
				local c3 = string.char(65, 66, 67)
				local okBad2 = pcall(function() return string.char(65, 999) end)
				local okBad3 = pcall(function() return string.char(65, 66, 999) end)

				local function add0() return 10 end
				local function add1(x) return x + 1 end
				local function add2(x, y) return x + y end
				local function fail0() error("e0", 0) end
				local function fail1(m) error(m, 0) end
				local function fail2(a, b) error(a .. b, 0) end
				local ok0, r0 = pcall(add0)
				local ok1, r1 = pcall(add1, 5)
				local ok2, r2 = pcall(add2, 3, 4)
				local ef0, em0 = pcall(fail0)
				local ef1, em1 = pcall(fail1, "e1")
				local ef2, em2 = pcall(fail2, "e", "2")
				-- Inside coroutine -> slow pcall path for 0/1/2 args
				local pco = coroutine.create(function(x)
					local a0, v0 = pcall(add0)
					local a1, v1 = pcall(add1, x)
					local a2, v2 = pcall(add2, x, 2)
					local y = coroutine.yield(v0 + v1 + v2)
					coroutine.yield(y + 1)
					return if a0 and a1 and a2 then y * 2 else -1
				end)
				local cr1, cv1 = coroutine.resume(pco, 4)
				local cr2, cv2 = coroutine.resume(pco, 9)
				local cr3, cv3 = coroutine.resume(pco)
				local badR1 = pcall(function() local _a, _b = coroutine.resume(123) return _a, _b end)
				local badR2 = pcall(function() local _a, _b = coroutine.resume(123, 1) return _a, _b end)
				local errCo = coroutine.create(function() error("boom", 0) end)
				local erOk, erMsg = coroutine.resume(errCo)

				-- Lifted while headers (<=, <, truthy, ~=, ~= 0, nested in for, and early break/return + normal exit)
				local function wTests(a, b, stopEarly)
					local i, s = 1, 0
					while i <= a do s += i; i += 1 end
					local j = 0
					while j < b do s += j; j += 1 end
					local flag: any = 3
					while flag do s += flag; flag = if flag > 1 then flag - 1 else nil end
					local u, v = a, b
					while u ~= v do if u > v then u -= 1 else v -= 1 end end
					local g1, g2 = 48, 18
					while g2 ~= 0 do local t = g1 % g2; g1 = g2; g2 = t end
					for outer = 1, 20 do
						local inn = 1
						while inn <= 2 do s += inn; inn += 1 end
					end
					local k = 1
					while k <= a do if stopEarly and k == 4 then break end; k += 1 end
					local m = 1
					while m < a do if stopEarly and m == 3 then return s + u + g1 + k + m end; m += 1 end
					return s + u + g1 + k + m
				end
				local wt = wTests(5, 3, true) + wTests(5, 3, false)

				-- fixedRetKind == 2 (0, 1, 2 params) & vararg inside coroutine
				local function ret2_0() return 1, 2 end
				local function ret2_1(x) return x, x + 1 end
				local function ret2_2(x, y) return x + y, x - y end
				local a0, b0 = ret2_0()
				local a1, b1 = ret2_1(3)
				local a2, b2 = ret2_2(7, 2)
				local function vsum(...) local t = { ... }; return #t + (t[1] or 0) end
				local vMain = vsum(10, 20)
				local vCo = coroutine.create(function() return vsum(5, 6) end)
				local _, vCoRes = coroutine.resume(vCo)

				-- DirectBlocks pure load/move/upval/table pairs (same-line pairs for throwing loads)
				local uA, uB = { x = 2, y = 5 }, { 10, 20 }
				local function sum3(p, q, r) return p + q + r end
				local function pairTest(o1, o2, idx1, idx2)
					local pq = o1.x + o2.y
					local rs = uB[idx1] + uB[idx2]
					local mm = sum3(pq, rs, idx1)
					local function inner(z)
						local x1, x2 = uA, uB
						local y1 = uA.x
						local y2 = uB[1]
						local m1, m2 = z, uA
						local m3, m4 = z, o1.x
						local c0, c1k = 1, o1.y
						return x1.x + x2[1] + y1 + y2 + m1 + m2.y + m3 + m4 + c0 + c1k
					end
					return pq + rs + mm + inner(3)
				end
				local pt = pairTest(uA, uA, 1, 2)

				return c1 .. c2 .. c3, okBad2, okBad3, ok0 and ok1 and ok2, r0 + r1 + r2,
					ef0 or ef1 or ef2, em0 .. em1 .. em2, cr1 and cr2 and cr3, cv1 + cv2 + cv3,
					badR1, badR2, erOk, erMsg, wt, a0 + b0 + a1 + b1 + a2 + b2, vMain + vCoRes, pt
			end
		]],
			{ name = "=direct_fast_cov", compile = { optimizationLevel = 2 } }
		))()
		local dfS, dfB2, dfB3, dfOk, dfSum, dfEf, dfEm, dfCr, dfCv, dfBr1, dfBr2, dfEo, dfEmsg, dfWt, dfR2, dfVs, dfPt =
			fnDirectFast()
		sert.eq(dfS, "AABABC")
		sert.eq(dfB2, false)
		sert.eq(dfB3, false)
		sert.eq(dfOk, true)
		sert.eq(dfSum, 23)
		sert.eq(dfEf, false)
		sert.eq(dfEm, "e0e1e2")
		sert.eq(dfCr, true)
		sert.eq(dfCv, 49)
		sert.eq(dfBr1, false)
		sert.eq(dfBr2, false)
		sert.eq(dfEo, false)
		sert.eq(dfEmsg, "boom")
		sert.eq(dfWt, 204)
		sert.eq(dfR2, 24)
		sert.eq(dfVs, 19)
		sert.eq(dfPt, 118)

		-- Exercise host-boundary entry and recursive pool fallback on entrySingleShot & fixedRetKind == 2 (0/1/2 params)
		local ss0, ss1, ss2, r20, r21, r22 = assert(Ouro.load(
			[[
			local function s0() return 7 end
			local function s1(a) return a + 1 end
			local function s2(a, b) return a + b end
			local depth = 0
			local function r20()
				if depth == 0 then
					depth = 1
					local x, y = r20()
					depth = 0
					return x + 1, y + 1
				end
				return 1, 2
			end
			local function r21(n)
				if n > 0 then
					local x, y = r21(n - 1)
					return x + 1, y + 2
				end
				return 0, 0
			end
			local function r22(n, k)
				if n > 0 then
					local x, y = r22(n - 1, k)
					return x + k, y + 1
				end
				return 0, 0
			end
			return s0, s1, s2, r20, r21, r22
		]],
			{ name = "=entry_ret2_cov", compile = { optimizationLevel = 2 } }
		))()
		sert.eq(ss0(), 7)
		sert.eq(ss1(4), 5)
		sert.eq(ss2(3, 6), 9)
		local r20a, r20b = r20()
		local r21a, r21b = r21(2)
		local r22a, r22b = r22(2, 3)
		sert.eq(r20a + r20b + r21a + r21b + r22a + r22b, 19)

		-- Exercise DirectCallFast.pcall with non-folded pure env (checkEnv ~= nil) + LOP_FASTPCALL fallback
		local envPc = VM.createEnvironment()
		local fnFastPcallEnv = assert(Ouro.load(
			[[
			return function(f, x)
				local ok, r = pcall(f, x)
				return ok, r
			end
		]],
			{ name = "=fast_pc_env", env = envPc, compile = { optimizationLevel = 2 } }
		))()
		local fpeOk, fpeR = fnFastPcallEnv(function(v: number)
			return v * 2
		end, 6)
		sert.eq(fpeOk, true)
		sert.eq(fpeR, 12)

		-- Exercise DirectCallFast.pcall without LOP_FASTPCALL (runSlowPcall 0/1/2 args inside coroutine) & non-clean env GETGLOBAL
		local fnNoFastPcall = assert(Ouro.load(
			[[
			return function()
				local function f0() return 1 end
				local function f1(a) return a + 1 end
				local function f2(a, b) return a + b end
				local co = coroutine.create(function()
					local ok0, r0 = pcall(f0)
					local ok1, r1 = pcall(f1, 2)
					local ok2, r2 = pcall(f2, 3, 4)
					return if ok0 and ok1 and ok2 then r0 + r1 + r2 else -1
				end)
				local _, res = coroutine.resume(co)
				return res
			end
		]],
			{ name = "=no_fpc", compile = { optimizationLevel = 2, disabledBuiltins = { "pcall" } } }
		))()
		sert.eq(fnNoFastPcall(), 11)

		local mtEnv = setmetatable({ gVal = 41 }, { __index = VM.createEnvironment() })
		local fnMtGlob =
			assert(Ouro.load("return function() return gVal + 1 end", { name = "=mt_glob", env = mtEnv }))()
		sert.eq(fnMtGlob(), 42)

		local fnWhileCoerce = assert(Ouro.load(
			[[
			local function wNested(n)
				local s = 0
				for i = 1, n do
					local j = 1
					while j <= i do s += j; j += 1 end
				end
				return s
			end
			local function wEarlyLe(n, stop)
				local k = 1
				while k <= n do if k == stop then return k end; k += 1 end
				return 0
			end
			local function wEarlyLt(n, stop)
				local k = 1
				while k < n do if k == stop then return k end; k += 1 end
				return 0
			end
			return function(n)
				local fs = 0
				for i = "1", "4", "1" do fs += i end
				local ok1 = pcall(function() for _ = "x", 2 do end end)
				local ok2 = pcall(function() for _ = 1, "x" do end end)
				local ok3 = pcall(function() for _ = 1, 2, "x" do end end)
				return fs + wNested(n) + wEarlyLe(n, 2) + wEarlyLe(n, 99) + wEarlyLt(n, 2) + wEarlyLt(n, 99),
					ok1 or ok2 or ok3, wNested, wEarlyLe, wEarlyLt
			end
		]],
			{ name = "=w_coerce", compile = { optimizationLevel = 2 } }
		))()
		local wcSum, wcBad = fnWhileCoerce(4)
		sert.eq(wcSum, 34)
		sert.eq(wcBad, false)
	end)
end)

if not sert._bundled then
	return sert.run(sert.parseCliArgs(...))
end
return nil
