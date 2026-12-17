--!strict
local BytecodeBuilder = require("../src/Internal/BytecodeBuilder")
local BytecodeDefs = require("../src/Internal/BytecodeDefs")
local Parser = require("../")
local VM = require("../src/VM")
local sert = require("@sert") :: any

local Opcodes = BytecodeDefs.Opcodes
local describe = sert.describe
local test = sert.test
local expect = sert

describe("Direct VM specialization and fallback coverage", function()
	test("Direct VM recursive pools, multi-unboxed closures, tail setmetatable, and coroutine wrap/pcall", function()
		local src = [[
-- 1. Recursive entrySingleShot closures across 0..3 params (with and without upvals)
local base = 1
local function r0()
	return 7
end
local function r1NoUv(n)
	if n <= 0 then return 0 end
	return n + r1NoUv(n - 1)
end
local function r1Uv(n)
	if n <= 0 then return base end
	return n + r1Uv(n - 1)
end
local function r2NoUv(n, acc)
	if n <= 0 then return acc end
	return r2NoUv(n - 1, acc + n)
end
local function r2Uv(n, acc)
	if n <= 0 then return acc + base end
	return r2Uv(n - 1, acc + n)
end
local function r3NoUv(n, a, b)
	if n <= 0 then return a + b end
	return r3NoUv(n - 1, a + 1, b + 2)
end

-- 2. multiUnboxedCount == 2 closures: fixedRetKind == 1 (0, 1, 2 params) and fixedRetKind == -1 (0, 1, 2, 3 rets)
local function makeMulti(u2)
	local ref = {}
	ref.m0 = function()
		if ref.d > 0 then
			ref.d -= 1
			return 1 + ref.m0()
		end
		return u2
	end
	ref.m1 = function(n)
		if n <= 0 then return u2 end
		return 1 + ref.m1(n - 1)
	end
	ref.m2 = function(n, x)
		if n <= 0 then return x + u2 end
		return ref.m2(n - 1, x + 1)
	end
	ref.m2s = function(a, b)
		return a + b + u2 + ref.d
	end
	ref.mVar = function(mode)
		if mode == 0 then return
		elseif mode == 1 then return u2
		elseif mode == 2 then return u2, u2 + 1
		elseif mode == 3 then return u2, u2 + 1, u2 + 2
		else
			local r1, r2, r3 = ref.mVar(mode - 4)
			if mode == 4 then return
			elseif mode == 5 then return r1
			elseif mode == 6 then return r1, r2
			else return r1, r2, r3
			end
		end
	end
	return ref
end
local ref = makeMulti(20)
ref.d = 3
local _m0a = ref.m0()
ref.d = 3
local m0v = ref.m0()
local _m1a = ref.m1(4)
local m1v = ref.m1(4)
local _m2a = ref.m2(4, 1)
local m2v = ref.m2(4, 1)
local reMt
reMt = {
	__add = function(a, b)
		if a.n > 0 then
			return ref.m2s(setmetatable({ n = a.n - 1 }, reMt), b)
		end
		return b
	end,
}
local m2s1 = ref.m2s(setmetatable({ n = 2 }, reMt), 1)
local m2s2 = ref.m2s(setmetatable({ n = 2 }, reMt), 2)
local _mv0 = ref.mVar(4)
local _mv1 = ref.mVar(5)
local _mv2a, _mv2b = ref.mVar(6)
local _mv3a, _mv3b, _mv3c = ref.mVar(7)
local v0 = ref.mVar(4)
local v1 = ref.mVar(5)
local v2a, v2b = ref.mVar(6)
local v3a, v3b, v3c = ref.mVar(7)

-- Run recursive pool functions twice so freeHead pop paths are exercised
local _ = r1NoUv(4) + r1Uv(4) + r2NoUv(4, 0) + r2Uv(4, 0) + r3NoUv(4, 1, 2)

-- 3. fixedRetKind == 0 recursive 3-param (__newindex) and fixedRetKind == -1 (1, 2, 3 params)
local niSum = 0
local niMt
niMt = {
	__newindex = function(self, k, v)
		niSum += v
		if v > 1 then
			self[k] = v - 1
		end
	end,
}
local niObj = setmetatable({}, niMt)
niObj.a = 4
niObj.b = 4

local function var1(n)
	if n == 0 then return
	elseif n == 1 then return 11
	elseif n == 2 then return 11, 22
	elseif n == 3 then return 11, 22, 33
	end
	local r1, r2, r3 = var1(n - 4)
	if n == 4 then return
	elseif n == 5 then return r1
	elseif n == 6 then return r1, r2
	else return r1, r2, r3
	end
end
local function var2(n, x)
	if n == 0 then return
	elseif n == 1 then return x
	elseif n == 2 then return x, x + 1
	elseif n == 3 then return x, x + 1, x + 2
	end
	local r1, r2, r3 = var2(n - 4, x + 10)
	if n == 4 then return
	elseif n == 5 then return r1
	elseif n == 6 then return r1, r2
	else return r1, r2, r3
	end
end
local function var3(n, x, y)
	if n == 0 then return
	elseif n == 1 then return x + y
	elseif n == 2 then return x, y
	elseif n == 3 then return x, y, x + y
	end
	local r1, r2, r3 = var3(n - 4, x + 1, y + 1)
	if n == 4 then return
	elseif n == 5 then return r1
	elseif n == 6 then return r1, r2
	else return r1, r2, r3
	end
end
local _va = var1(4)
local _vb = var2(4, 3)
local _vc = var3(4, 1, 2)
local va1 = var1(5)
local va2a, va2b = var1(6)
local va3a, va3b, va3c = var1(7)
local vb1 = var2(5, 3)
local vb2a, vb2b = var2(6, 3)
local vb3a, vb3b, vb3c = var2(7, 3)
local vc0 = var3(4, 1, 2)
local vc1 = var3(5, 1, 2)
local vc2a, vc2b = var3(6, 1, 2)
local vc3a, vc3b, vc3c = var3(7, 1, 2)

-- 4. Tail setmetatable (ret1 + openRet + locked __metatable + fallback error)
local mtTail = { __metatable = "locked", __add = function(a, b) return setmetatable({ v = a.v + b.v }, mtTail) end }
local function makeTailOpen(v)
	return setmetatable({ v = v }, mtTail)
end
local function makeTailFixed(v)
	local t = setmetatable({ v = v }, mtTail)
	return t
end
local tSum = (makeTailOpen(3) + makeTailFixed(4)).v
local okBadMt = pcall(function() return setmetatable(123 :: any, {}) end)

-- 5. DUPCLOSURE with nups == 1 cache hit and generic-for custom iterator fallback
local dupConst = 5
local function makeDup()
	return function(x) return x + dupConst end
end
local d1, d2 = makeDup(), makeDup()
local dupOk = (d1 == d2) and (d1(2) == 7)

local customSum = 0
local mtArr = setmetatable({ 10, 20, 30 }, {})
for k, v in ipairs(mtArr) do
	if k == 3 then
		customSum += v
		break
	end
	customSum += k + v
end

-- 6. Closures with 2/3 upvals (mixed LCT_UPVAL, LCT_VAL, LCT_REF) and deep pcall (>32) + xpcall multret
local function makeOuter4(a1, a2, a3, a4)
	return function(loc)
		local mut = 1
		local f2up = function(x) return a1 + loc + x end
		local f3up = function(x) return a1 + a2 + a3 + x end
		local f2mut = function(x) mut += x; return mut + a4 end
		return f2up(1) + f3up(2) + f2mut(3) + a2 + a3 + a4
	end
end
local closureMix = makeOuter4(1, 2, 3, 4)(10)

local function deepPcall(d, mode)
	if d > 0 then
		local ok, a, b, c, e, f = pcall(deepPcall, d - 1, mode)
		if not ok then return -1 end
		if mode == 0 then return 0
		elseif mode == 1 then return a
		elseif mode == 2 then return (a or 0) + (b or 0)
		else return (a or 0) + (b or 0) + (c or 0) + (e or 0) + (f or 0)
		end
	end
	if mode == -1 then error("deep-err", 2)
	elseif mode == 0 then return
	elseif mode == 1 then return 7
	elseif mode == 2 then return 3, 4
	else return 1, 2, 3, 4, 5
	end
end
local dpSum = deepPcall(34, -1) + deepPcall(34, 0) + deepPcall(34, 1) + deepPcall(34, 2) + deepPcall(34, 5)
local xok, x1, x2, x3, x4, x5 = xpcall(function() return 1, 2, 3, 4, 5 end, function(e) return e end)
local xpSum = if xok then x1 + x2 + x3 + x4 + x5 else -1

return r0() + r1NoUv(5) + r1Uv(5) + r2NoUv(5, 0) + r2Uv(5, 0) + r3NoUv(4, 1, 2),
	m0v + m1v + m2v + m2s1 + m2s2 + (v0 or 0) + v1 + v2a + v2b + v3a + v3b + v3c,
	niSum + va1 + va2a + va2b + va3a + va3b + va3c + vb1 + vb2a + vb2b + vb3a + vb3b + vb3c + (vc0 or 0) + vc1 + vc2a + vc2b + vc3a + vc3b + vc3c,
	tSum, okBadMt, dupOk and customSum == 63 and closureMix == 37 and dpSum == (-1 + 0 + 7 + 7 + 15) and xpSum == 15, ref.mVar, ref.m2s
]]
		local bc = assert(Parser.compile(src, { optimizationLevel = 2 }))
		local fn = assert(VM.loadBytecode(bc, { name = "=direct_cov_a" }))
		local s1, s2, s3, tSum, okBadMt, dupOk, hostMVar, hostM2s = fn()
		sert.eq(s1, 7 + 15 + 16 + 15 + 16 + 15)
		sert.eq(s2, 23 + 24 + 25 + 61 + 62 + 0 + 20 + 41 + 63)
		sert.eq(s3, 20 + 11 + 33 + 66 + 13 + 27 + 42 + 0 + 5 + 5 + 10)
		sert.eq(tSum, 7)
		sert.eq(okBadMt, false)
		sert.eq(dupOk, true)
		sert.eq(hostMVar(1), 20)
		sert.eq(hostM2s(1, 2), 23)

		-- Separate chunk without setmetatable so Direct VM handles coroutine fastpaths
		local coSrc = [[
local function runCoTests(nYield)
	local coP = coroutine.create(function()
		local okInner, val = pcall(function()
			coroutine.yield(100)
			return 200
		end)
		return if okInner then val else -1
	end)
	local okP1, rP1 = coroutine.resume(coP)
	local okP2, rP2 = coroutine.resume(coP)

	local okSlowP, slowRes = pcall(function()
		local coS = coroutine.create(function(a)
			coroutine.yield(a + 1)
			return a + 2
		end)
		local ok1, v1s = coroutine.resume(coS, 5)
		local ok2, v2s = coroutine.resume(coS)
		local coErr = coroutine.create(function()
			error("co-boom", 0)
		end)
		local okE, msgE = coroutine.resume(coErr)
		local okBad1 = pcall(function()
			local a, b = coroutine.resume(("bad" :: any))
			return a, b
		end)
		local okBad2 = pcall(function()
			local a, b = coroutine.resume(("bad" :: any), 1)
			return a, b
		end)
		return ok1 and ok2 and v1s == 6 and v2s == 7 and not okE and msgE == "co-boom" and not okBad1 and not okBad2
	end)

	local coL = coroutine.create(function(limit)
		for i = 1, limit do
			coroutine.yield(i)
		end
		return 10
	end)
	local latchSum = 0
	local okL0, vL0 = coroutine.resume(coL, nYield)
	if okL0 and vL0 then
		latchSum += vL0
	end
	for _ = 1, nYield do
		local okL, vL = coroutine.resume(coL)
		if okL and vL then
			latchSum += vL
		end
	end

	return okP1 and okP2 and rP1 == 100 and rP2 == 200 and okSlowP and slowRes and latchSum == 20
end
local coRes = runCoTests(4) and runCoTests(4)

local wOk = coroutine.wrap(function(a)
	coroutine.yield(a + 1)
	return a + 2, a + 3
end)
local w1 = wOk(10)
local w2a, w2b = wOk()
local wErr = coroutine.wrap(function()
	local bad: any = nil
	return bad + 1
end)
local okWErr, msgWErr = pcall(wErr)

return coRes, w1 == 11 and w2a == 12 and w2b == 13 and not okWErr and type(msgWErr) == "string"
]]
		local bcCo = assert(Parser.compile(coSrc, { optimizationLevel = 2 }))
		local fnCo = assert(VM.loadBytecode(bcCo, { name = "=direct_cov_co" }))
		local coPOk, wrapOk = fnCo()
		sert.eq(coPOk, true)
		sert.eq(wrapOk, true)

		-- DirectBlocks ADD+SETUPVAL isLatch (1-upval and 2-upval), MOVE+SUB/MUL, custom ipairs FORGPREP_INEXT fallback, and deep pcall bridge throw
		local loopSrc = [[
local function makeAcc1()
	local acc = 0
	return function(n)
		for i = 1, n do
			acc = acc + i
		end
		return acc
	end
end
local function makeAcc2()
	local a, b = 0, 1
	return function(n)
		for i = 1, n do
			a = a + i
		end
		return a + b
	end
end
local function subMul(a, b, c)
	local x = a
	local y = b - c
	local z = x
	local w = b * c
	return x + y + z + w
end
local function deepThrow(d)
	if d > 0 then
		local ok, r = pcall(deepThrow, d - 1)
		if not ok then return r end
		return r
	end
	error("bridge-boom")
end
local f1, f2 = makeAcc1(), makeAcc2()
local errBridge = deepThrow(34)
return f1(5) + f2(5) + subMul(4, 9, 3), errBridge
]]
		local bcLoop = assert(Parser.compile(loopSrc, { optimizationLevel = 2 }))
		local fnLoop = assert(VM.loadBytecode(bcLoop, { name = "=direct_cov_loop" }))
		local loopSum, errBridge = fnLoop()
		sert.eq(loopSum, 15 + 16 + (4 + 6 + 4 + 27))
		expect(type(errBridge) == "string" and string.find(errBridge, "bridge-boom", 1, true) ~= nil, "bridge err")

		-- Custom env ipairs -> Direct FORGPREP_INEXT runPairForgFallback
		local customForgBc = assert(Parser.compile(
			[[
local s = 0
for k, v in ipairs({ 10, 20, 30 }) do
	if k == 3 then
		s += v
		break
	end
	s += k + v
end
return s
]],
			{ optimizationLevel = 2 }
		))
		local customEnv = {
			ipairs = function(t: { number })
				return function(st: { number }, idx: number): (number?, number?)
					local ni = idx + 1
					if ni > #st then
						return nil, nil
					end
					return ni, st[ni]
				end,
					t,
					0
			end,
		}
		local fnCustomForg = assert(VM.loadBytecode(customForgBc, { env = customEnv, name = "=direct_cov_forg" }))
		sert.eq(fnCustomForg(), 63)

		-- Clean Direct FORGPREP_NEXT with non-nil init ctrl -> runPairForgFallback
		local nextFallbackBc = assert(Parser.compile(
			[[
local tbl = { a = 10, b = 20, c = 30 }
local firstK = next(tbl)
local seen = 0
for k, v in next, tbl, firstK do
	seen += v
	if seen >= 20 then
		break
	end
end
return seen >= 10
]],
			{ optimizationLevel = 2 }
		))
		local fnNextFallback = assert(VM.loadBytecode(nextFallbackBc, { name = "=direct_cov_next_fb" }))
		sert.eq(fnNextFallback(), true)

		-- Direct non-clean env GETGLOBAL + shadowed pairs -> runPairForgFallback (stays on Direct VM via pure guest closure)
		local customDirectBc = assert(Parser.compile(
			[[
local function customGen(st, idx)
	local ni = (idx or 0) + 1
	if ni > #st then
		return nil
	end
	return ni, st[ni]
end
pairs = function(t)
	return customGen, t, 0
end
local s = gx
for k, v in pairs({ 10, 20, 30 }) do
	if k == 3 then
		s += v
		break
	end
	s += k + v
end
return s
]],
			{ optimizationLevel = 2 }
		))
		local fnCustomDirect =
			assert(VM.loadBytecode(customDirectBc, { env = { gx = 100 }, name = "=direct_cov_pairs_fb" }))
		sert.eq(fnCustomDirect(), 163)

		-- Guarded VM generic-for with __iter metamethod (ThreadedCold VOP_FORGPREP with hasLimits)
		local guardedIterBc = assert(Parser.compile(
			[[
local t = setmetatable({ 10, 20, 30 }, {
	__iter = function(self)
		local i = 0
		return function()
			i += 1
			if i <= #self then
				return i, self[i]
			end
			return nil
		end
	end,
})
local s = 0
for k, v in t do
	s += k + v
end
local obj = setmetatable({ v = 5 }, {
	__index = function(_self, k)
		if k == "add" then
			return function(self, n)
				return self.v + n
			end
		end
		return nil
	end,
})
return s + obj:add(4)
]],
			{ optimizationLevel = 2 }
		))
		local fnGuardedIter = assert(VM.loadBytecode(guardedIterBc, { instructionLimit = 50000 }))
		sert.eq(fnGuardedIter(), 75)

		-- Non-canonical FORGPREP/FORGLOOP (branch targets FORGLOOP so loopByPrep/loopByLatch are nil -> Direct fallback)
		do
			local b = BytecodeBuilder.new()
			local fid = b:beginFunction(1, false)
			b:emitABC(Opcodes.LOP_LOADNIL, 1, 0, 0) -- pc 0
			b:emitABC(Opcodes.LOP_LOADNIL, 2, 0, 0) -- pc 1
			b:emitAD(Opcodes.LOP_LOADN, 5, 0) -- pc 2
			b:emitAD(Opcodes.LOP_JUMPIFNOT, 0, 2) -- pc 3 -> pc 6 (loopPc)
			b:emitAD(Opcodes.LOP_FORGPREP, 0, 1) -- pc 4 -> pc 6 (loopPc)
			b:emitABC(Opcodes.LOP_ADD, 5, 5, 4) -- pc 5 (bodyPc)
			b:emitAD(Opcodes.LOP_FORGLOOP, 0, -2) -- pc 6 -> pc 5 (bodyPc)
			b:emitAux(2) -- pc 7
			b:emitABC(Opcodes.LOP_RETURN, 5, 2, 0) -- pc 8
			b:endFunction(8, 0, 0, 0, 0)
			b:setMainFunction(fid)
			b:finalize()
			local fnNc = assert(VM.loadProto(b:toProtoModule(), { name = "=direct_cov_nc_forg" }))
			sert.eq(fnNc({ a = 4, b = 6 }), 10)
			local idx = 0
			local vals = { 3, 7 }
			local function genFn(): (number?, number?)
				idx += 1
				if idx <= #vals then
					return idx, vals[idx]
				end
				return nil, nil
			end
			sert.eq(fnNc(genFn), 10)
		end

		-- ThreadedLower LOADN + JUMPIFEQ / JUMPIFNOTEQ superop (number true, number false, and non-number slowNext)
		do
			local b = BytecodeBuilder.new()
			local fid = b:beginFunction(1, false)
			b:emitAD(Opcodes.LOP_LOADN, 1, 5) -- pc 0
			b:emitAD(Opcodes.LOP_JUMPIFEQ, 0, 6) -- pc 1 -> pc 8
			b:emitAux(1) -- pc 2
			b:emitAD(Opcodes.LOP_LOADN, 2, 7) -- pc 3
			b:emitAD(Opcodes.LOP_JUMPIFNOTEQ, 0, 5) -- pc 4 -> pc 10
			b:emitAux(2) -- pc 5
			b:emitAD(Opcodes.LOP_LOADN, 3, 2) -- pc 6
			b:emitABC(Opcodes.LOP_RETURN, 3, 2, 0) -- pc 7
			b:emitAD(Opcodes.LOP_LOADN, 3, 1) -- pc 8
			b:emitABC(Opcodes.LOP_RETURN, 3, 2, 0) -- pc 9
			b:emitAD(Opcodes.LOP_LOADN, 3, 3) -- pc 10
			b:emitABC(Opcodes.LOP_RETURN, 3, 2, 0) -- pc 11
			b:endFunction(6, 0, 0, 0, 0)
			b:setMainFunction(fid)
			b:finalize()
			local fnEq = assert(VM.loadProto(b:toProtoModule(), { instructionLimit = 5000 }))
			sert.eq(fnEq(5), 1)
			sert.eq(fnEq(7), 2)
			sert.eq(fnEq(9), 3)
			sert.eq(fnEq("str" :: any), 3)
		end

		-- Guarded VM fast pcall+error unwinding, ResourceLimits utf8 normalization chunking, and ThreadedCold table.create fastcall
		local guardedBc = assert(Parser.compile(
			[[
local ok1, e1 = pcall(function() error("guarded-err") end)
local ok2, e2 = pcall(function() error(123) end)
local ok3, e3 = pcall(function() error("raw-err", 0) end)
local okBig, eBig = pcall(function() error(string.rep("x", 150)) end)
local t = table.create(8)
return not ok1 and type(e1) == "string", not ok2 and type(e2) == "string", not ok3 and e3 == "raw-err", not okBig and type(eBig) == "string", type(t) == "table"
]],
			{ optimizationLevel = 2 }
		))
		local fnGuarded = assert(VM.loadBytecode(guardedBc, {
			instructionLimit = 50000,
			resourceLimits = { maxStringLength = 200, maxMemoryBytes = 100000 },
		}))
		local g1, g2, g3, g4, g5 = fnGuarded()
		sert.eq(g1, true)
		sert.eq(g2, true)
		sert.eq(g3, true)
		sert.eq(g4, true)
		sert.eq(g5, true)

		local tblCreateBc = assert(Parser.compile(
			[[
local a = table.create(4)
local b = table.create(0)
return type(a) == "table" and type(b) == "table"
]],
			{ optimizationLevel = 2 }
		))
		local fnTblCreate = assert(VM.loadBytecode(tblCreateBc, {
			resourceLimits = { maxTableSize = 64 },
		}))
		sert.eq(fnTblCreate(), true)

		if (utf8 :: any).nfcnormalize ~= nil then
			local utf8NormBc = assert(Parser.compile(
				[[
local big = string.rep("e\xCC\x81", 600)
local nfc = utf8.nfcnormalize(big)
local nfd = utf8.nfdnormalize(nfc)
local okBad = pcall(utf8.nfcnormalize, 123 :: any)
local okLim = pcall(utf8.nfdnormalize, string.rep("e\xCC\x81", 2000))
return #nfc < #big and #nfd == #big and not okBad and not okLim
]],
				{ optimizationLevel = 2 }
			))
			local fnUtf8 = assert(VM.loadBytecode(utf8NormBc, {
				resourceLimits = { maxStringLength = 4096, maxMemoryBytes = 200000 },
			}))
			sert.eq(fnUtf8(), true)
		end
	end)

	sert.test("Direct VM hostC dispatch, concat 5..8, multret pcall, open-arg calls, and DirectBlocks pairs", function()
		local src = [[
local function checkAll(nLoop, a0, b0, c0, d0, e0, f0, g0, h0)
	local total = 0
	-- 1. Static hostC dispatch (0..4 args, 0..4 rets, latch & tail)
	local buf = buffer.create(32)
	for i = 0, 3 do
		buffer.writebits(buf, i * 8, 8, i * 7 + 3)
	end
	for i = 0, 3 do
		buffer.fill(buf, 16 + i, i + 1, 1)
	end
	for i = 0, 3 do
		total += buffer.readbits(buf, i * 8, 8)
	end
	local packed = string.pack("<I4i2B", 17, -5, 42)
	local u1, u2, u3 = string.unpack("<I4i2B", packed)
	local p4 = string.pack("<BBBB", 1, 2, 3, 4)
	local q1, q2, q3, q4 = string.unpack("<BBBB", p4)
	total += u1 + u2 + u3 + q1 + q2 + q3 + q4
	local f1, f2 = string.find("alpha,gamma,beta", "gamma", 1, true)
	local f3, f4 = string.find("alpha,gamma,beta", "gamma", 1)
	local f5, f6 = string.find("alpha,gamma,beta", "gamma")
	total += (f1 or 0) + (f2 or 0) + (f3 or 0) + (f4 or 0) + (f5 or 0) + (f6 or 0)
	local function tailHostC0() return math.random() end
	local function tailHostC1(x) return string.len(x) end
	local function tailHostC2(a, b) return string.rep(a, b) end
	local function tailHostC3(a, b, c) return string.sub(a, b, c) end
	local function tailHostC4(a, b, c, d) return string.pack(a, b, c, d) end
	total += (if tailHostC0() >= 0 then 1 else 0) + tailHostC1("abc") + #tailHostC2("x", 3) + #tailHostC3("abcd", 2, 3) + #tailHostC4("<BBB", 1, 2, 3)
	for i = 1, 2 do
		local _ = string.len("hi")
	end
	for i = 1, 2 do
		local _ = math.random()
	end
	for i = 1, 2 do
		local _ = string.rep("a", i)
	end
	for i = 1, 2 do
		local _ = string.sub("abcd", 1, i)
	end
	for i = 1, 2 do
		local _ = string.pack("<BBB", i, i, i)
	end
	for i = 1, 2 do
		table.clear({})
	end
	local arrTmp = {}
	for i = 1, 2 do
		table.insert(arrTmp, i)
	end
	for i = 1, 2 do
		table.insert(arrTmp, 1, i)
	end
	total += #arrTmp

	-- 2. Dynamic 4-arg and 3-ret calls + open-arg / open-ret forwarding (0..4 args)
	local function dyn4(a, b, c, d)
		return a + b + c + d, a - b, c * d
	end
	local function dyn0() return 1, 2, 3 end
	local function dyn1(a) return a, a + 1, a + 2 end
	local function dyn2(a, b) return a, b, a + b end
	local function dyn3(a, b, c) return a + b, b + c, c + a end
	local fns = { dyn0, dyn1, dyn2, dyn3, dyn4 }
	local d0a, d0b, d0c = fns[1]()
	local d1a, d1b, d1c = fns[2](5)
	local d2a, d2b, d2c = fns[3](5, 6)
	local d3a, d3b, d3c = fns[4](1, 2, 3)
	local d4a = fns[5](1, 2, 3, 4)
	local d4x, d4y = fns[5](1, 2, 3, 4)
	total += d0a + d0b + d0c + d1a + d1b + d1c + d2a + d2b + d2c + d3a + d3b + d3c + d4a + d4x + d4y

	local function retN(n)
		if n == 0 then return end
		if n == 1 then return 10 end
		if n == 2 then return 10, 20 end
		if n == 3 then return 10, 20, 30 end
		if n == 4 then return 10, 20, 30, 40 end
		return 10, 20, 30, 40, 50
	end
	local function sumV(...)
		local s = 0
		for i = 1, select("#", ...) do s += select(i, ...) end
		return s
	end
	local function fwd(n) return sumV(retN(n)) end
	local function fwd3(a, b, c) return dyn3(a, b, c) end
	total += fwd(0) + fwd(1) + fwd(2) + fwd(3) + fwd(4) + fwd(5) + select(1, fwd3(1, 2, 3))

	-- 3. CONCAT 5, 6, 7, 8 operands (runtime params prevent O2 literal folding)
	total += #(a0 .. b0 .. c0 .. d0 .. e0)
		+ #(a0 .. b0 .. c0 .. d0 .. e0 .. f0)
		+ #(a0 .. b0 .. c0 .. d0 .. e0 .. f0 .. g0)
		+ #(a0 .. b0 .. c0 .. d0 .. e0 .. f0 .. g0 .. h0)

	-- 3b. Exercise DirectBlocks extra pairs & latch returns (runtime nLoop prevents O2 unrolling)
	local sparse = {}
	for i = 1, nLoop do
		sparse[i * 17] = i * 3 + 1
	end
	for i = 1, nLoop do
		total += sparse[i * 17] + nLoop
	end
	local delT = {}
	for i = 1, nLoop do
		delT[i % 4] = i
	end
	for i = 1, nLoop do
		delT[i * 1] = nil
	end
	local arrA, arrB = { 1, 2, 3, 4, 5 }, { 5, 6, 7, 8, 9 }
	for i = 1, nLoop do
		total += arrA[i] * arrB[i]
	end
	local hi, lo = nLoop + 5, 1
	while lo < hi do
		lo += 1; hi -= 1
	end
	total += lo + hi
	local subAcc, modAcc, signAcc = 100, 17, 1
	for i = 1, nLoop do
		subAcc = subAcc - i
	end
	for i = 1, nLoop do
		modAcc = (modAcc + i) % 13
	end
	for i = 1, nLoop do
		signAcc = -signAcc
	end
	total += subAcc + modAcc + signAcc

	-- 3c. Recursive freeHead pool pop+push across numparams 0, 1, 2, 3 (both with and without upvals)
	local cnt0 = 0
	local function rec0u()
		if cnt0 < 4 then
			cnt0 += 1
			return 1 + rec0u()
		end
		return 0
	end
	local function rec1u(n)
		if n <= 0 then return 0 end
		return n + rec1u(n - 1)
	end
	local function rec2u(n, k)
		if n <= 0 then return 0 end
		return k + rec2u(n - 1, k)
	end
	local function rec3u(n, a, b)
		if n <= 0 then return 0 end
		return a + b + rec3u(n - 1, a, b)
	end
	local function rec2NoUv(selfFn, n)
		if n <= 0 then return 0 end
		return n + selfFn(selfFn, n - 1)
	end
	local function rec3NoUv(selfFn, n, a)
		if n <= 0 then return 0 end
		return a + selfFn(selfFn, n - 1, a)
	end
	total += rec0u(); cnt0 = 0; total += rec0u()
	total += rec1u(4) + rec1u(4)
	total += rec2u(4, 2) + rec2u(4, 2)
	total += rec3u(4, 1, 2) + rec3u(4, 1, 2)
	total += rec2NoUv(rec2NoUv, 4) + rec2NoUv(rec2NoUv, 4)
	total += rec3NoUv(rec3NoUv, 4, 3) + rec3NoUv(rec3NoUv, 4, 3)
	-- Exercise non-constant-folded hostC nrets 2 & 3 with 1..4 args + 0-arg hostC
	local pk3 = string.pack("<BBB", 4, 5, 6)
	local p3a, p3b, p3c = string.unpack("<BBB", pk3, 1)
	local p3d, p3e, p3f = pairs(arrA)
	local sFindA, sFindB = string.find("hello world", "world", 1, true)
	local mRand = math.random()
	total += p3a + p3b + p3c + (if p3d and p3e then 1 else 0) + (if p3f == nil then 1 else 0) + (sFindA or 0) + (sFindB or 0) + (if mRand >= 0 then 1 else 0)
	-- Exercise non-clean-env FASTPCALL guard check & deepPcallN at depth == 32
	local function deepPcall32(d)
		if d == 0 then
			local o1a = pcall(function() return 1 end)
			local o1b = pcall(function(x) return x end, 2)
			local o1c = pcall(function(x, y) return x + y end, 2, 3)
			local o3a, a3, b3 = pcall(function() return 1, 2 end)
			local o3b, c3, d3 = pcall(function(x) return x, x + 1 end, 3)
			local o3c, e3, f3 = pcall(function(x, y) return x, y end, 3, 4)
			local o4a, a4, b4, c4 = pcall(function() return 1, 2, 3 end)
			local o4b, d4, e4, f4 = pcall(function(x) return x, x + 1, x + 2 end, 4)
			local o4c, g4, h4, i4 = pcall(function(x, y) return x, y, x + y end, 4, 5)
			return (if o1a and o1b and o1c and o3a and o3b and o3c and o4a and o4b and o4c then a3 + b3 + c3 + d3 + e3 + f3 + a4 + b4 + c4 + d4 + e4 + f4 + g4 + h4 + i4 else -1)
		end
		local _, v = pcall(deepPcall32, d - 1)
		return v
	end
	total += deepPcall32(32)

	-- 4. Multi-return FASTPCALL (nrets 1, 3, 4 x nargs 0, 1, 2 + error + depth > 32)
	local function m0() return 1, 2, 3 end
	local function m1(x) return x, x + 1, x + 2 end
	local function m2(x, y) return x, y, x + y end
	local function boom() error("pcalln-boom", 0) end
	local ok1a = pcall(m0)
	local ok1b = pcall(m1, 2)
	local ok1c = pcall(m2, 2, 3)
	local ok1e = pcall(boom)
	local ok3a, r3a, r3b = pcall(m0)
	local ok3b, r3c, r3d = pcall(m1, 3)
	local ok3c, r3e, r3f = pcall(m2, 3, 4)
	local ok3e, e3m, e3n = pcall(boom)
	local ok4a, r4a, r4b, r4c = pcall(m0)
	local ok4b, r4d, r4e, r4f = pcall(m1, 4)
	local ok4c, r4g, r4h, r4i = pcall(m2, 4, 5)
	local ok4e, e4m, e4n, e4p = pcall(boom)
	assert(ok1a and ok1b and ok1c and not ok1e)
	assert(ok3a and ok3b and ok3c and not ok3e and e3m == "pcalln-boom" and e3n == nil)
	assert(ok4a and ok4b and ok4c and not ok4e and e4m == "pcalln-boom" and e4n == nil and e4p == nil)
	total += r3a + r3b + r3c + r3d + r3e + r3f + r4a + r4b + r4c + r4d + r4e + r4f + r4g + r4h + r4i

	local function deepPcall(d)
		if d == 0 then
			local o1 = pcall(m0)
			local o3, a3, b3 = pcall(m1, 7)
			local o4, a4, b4, c4 = pcall(m2, 7, 8)
			return (if o1 and o3 and o4 then a3 + b3 + a4 + b4 + c4 else -1)
		end
		local _, v = pcall(deepPcall, d - 1)
		return v
	end
	total += deepPcall(35)

	-- 5. DirectBlocks extra straight-line pairs, OOP/string makeCallMethod, and recursive void/general pools
	local t = { 10, 20, 30, 40, tag = 5, scale = 3 }
	local upT = { 2, 4, 6, 8 }
	for i = 1, 4 do
		local a = i * 2 + 1
		local b = i * 3 - 1
		local c = (i * 5) // 2
		local d = (i * 7) % 5
		local e = (i * i) + 2
		local f = (i * i) - 2
		local g = (i // 2) + (i % 2)
		local h = (a + b) // 2
		local j = (a / 2) + b
		local k = (a - b) + c
		local m = (i % 3) + 1
		local n = (i % 3) - 1
		local p = (i % 4) + 1
		local q = t[p] + t.tag
		local r = t[p] - 1
		local u = t[p] * 2
		local x = t[p] + t[m]
		local y = upT[p]
		t[p] = i * 2
		t[m] = i + 1
		local z = (i % 3)
		t[z + 1] = i
		t[99] = nil
		local w = t.scale * i
		t.tag = a - b
		t.scale = i * 2
		local mA, mB = i % 5, i % 7
		total += a + b + c + d + e + f + g + h + math.floor(j) + k + m + n + q + r + u + x + y + w + mA + mB
	end
	local objMt = {}
	objMt.__index = objMt
	function objMt:m0() return self.v end
	function objMt:m1(x) return self.v + x end
	function objMt:m2(x, y) return self.v + x + y end
	local obj = setmetatable({ v = 5 }, objMt)
	total += obj:m0() + obj:m1(2) + obj:m2(3, 4)
	local strObj = "abcdef"
	total += #strObj:upper() + #strObj:sub(2) + #strObj:sub(2, 4)

	-- Recursive void (numparams 1, 2) and multi-ret (numparams 3) pool reuse
	local vSum = 0
	local function recV1(n) if n > 0 then vSum += n; recV1(n - 1) end end
	local function recV2(a, b) if a > 0 then vSum += b; recV2(a - 1, b) end end
	local function tak(x, y, z)
		if y < x then return tak(tak(x - 1, y, z), tak(y - 1, z, x), tak(z - 1, x, y)) end
		return z
	end
	recV1(4); recV2(4, 2); recV1(4); recV2(4, 2); total += vSum + tak(6, 4, 2) + tak(6, 4, 2)
	-- Open-return tostring fastcall + math.tan/round/sign/exp/log
	local function openTostr(x)
		return tostring(x)
	end
	local function mathFcs(x)
		return math.exp(x) + math.log(x + 1) + math.tan(x) + math.round(x + 0.4) + math.sign(-x)
	end
	total += #openTostr(123) + math.floor(mathFcs(0.5))
	-- Missing method error on OOP object & string-named method on table
	local okMiss = pcall(function() return (obj :: any):missingMethodName() end)
	assert(not okMiss)
	local strNamedMt = {}
	strNamedMt.__index = strNamedMt
	function strNamedMt:upper() return 1 end
	function strNamedMt:sub(a, b) return a + (b or 0) end
	local strNamed = setmetatable({}, strNamedMt)
	total += strNamed:upper() + strNamed:sub(3) + strNamed:sub(3, 4)
	-- repeat-until with LOADN + JUMPIFLE at latch
	local ru = 0
	for i = 1, 5 do
		local v = i * 7 + 3
		repeat
			v = v // 2 + v % 3
			ru += v
		until v <= 5
	end
	total += ru
	return total
end
return checkAll(5, "a", "b", "c", "d", "e", "f", "g", "h")
]]
		local bc = assert(Parser.compile(src, { optimizationLevel = 2 }))
		local fnDirect = assert(VM.loadBytecode(bc, { name = "=direct_step12_cov" }))
		local fnThreaded = assert(VM.loadBytecode(bc, { name = "=threaded_step12_cov", instructionLimit = 500000 }))
		local rDirect = fnDirect()
		local rThreaded = fnThreaded()
		sert.eq(rDirect, rThreaded)
		sert.gt(rDirect, 0)

		-- Separate chunk with _G recursion (tests dynamic 1-level GETIMPORT + no-upval 1-param freeHead pool)
		local gRecBc = assert(Parser.compile(
			[[
_G.__ouro_rec1 = function(n)
	if n <= 0 then return 0 end
	return n + _G.__ouro_rec1(n - 1)
end
local r = _G.__ouro_rec1(4) + _G.__ouro_rec1(4)
_G.__ouro_rec1 = nil
return r
]],
			{ optimizationLevel = 2 }
		))
		sert.eq(assert(VM.loadBytecode(gRecBc, { name = "=direct_grec" }))(), 20)

		-- Non-frozen clean env FASTPCALL multi-return (checkEnv guard + invalidation fallback)
		local nfEnv = VM.createEnvironment()
		local nfBc = assert(Parser.compile(
			[[
local function f(x) return x, x + 1, x + 2 end
return function(n)
	local ok1 = pcall(f, n)
	local ok3, a, b = pcall(f, n)
	local ok4, c, d, e = pcall(f, n)
	return (if ok1 and ok3 and ok4 then a + b + c + d + e else -1)
end
]],
			{ optimizationLevel = 2 }
		))
		local nfFn = assert(VM.loadBytecode(nfBc, { name = "=direct_nf_pcalln", env = nfEnv }))()
		sert.eq(nfFn(5), 5 + 6 + 5 + 6 + 7)
		nfEnv.pcall = function(fn: any, ...: any)
			return true, fn(...)
		end
		sert.eq(nfFn(5), 5 + 6 + 5 + 6 + 7)

		-- Cross-module globalPolicyEpoch bump re-arms unrelated valid Direct closures seamlessly
		local modABc = assert(Parser.compile("return function(x) return x + 10 end", { optimizationLevel = 2 }))
		local modAFn = assert(VM.loadBytecode(modABc, { name = "=direct_modA" }))()
		local envB = VM.createEnvironment()
		local modBBc = assert(Parser.compile("return function(x) return math.abs(x) end", { optimizationLevel = 2 }))
		local modBFn = assert(VM.loadBytecode(modBBc, { name = "=direct_modB", env = envB }))()
		sert.eq(modAFn(1), 11)
		sert.eq(modBFn(-3), 3)
		envB.math = {
			abs = function(v: number)
				return v * -2
			end,
		}
		sert.eq(modBFn(-3), 6)
		local callerBc = assert(Parser.compile("local fa, fb = ...; return fa(5) + fb(-3)", { optimizationLevel = 2 }))
		local callerFn = assert(VM.loadBytecode(callerBc, { name = "=direct_cross_epoch" }))
		sert.eq(callerFn(modAFn, modBFn), 15 + 6)
	end)

	test(
		"Direct VM inlined FORN bodies, vararg pack fusion, tail-multret, 4-arg factories, and lifted while headers preserve exact semantics and error lines",
		function()
			-- 1. Inlined 1-op & 2-op FORN bodies + early-exit singleStep FORN + exact error line numbers
			local fornSrc = [[
				return function(d, idx)
					local s1, s2, s3, s4, s5, s6, s7, s8 = 0, 0, 100, 1, 0, 100, 1, 0
					for i = 1, 10 do s1 = s1 + i end
					for i = 1, 10 do s2 = i + s2 end
					for i = 1, 10 do s8 = s8 + d end
					for i = 1, 5 do s3 = s3 - i end
					for i = 1, 4 do s4 = s4 * i end
					for i = 1, 10 do s5 = s5 + 2 end
					for i = 1, 10 do s6 = s6 - 3 end
					for i = 1, 4 do s7 = s7 * 2 end
					local arr = { 2, 4, 6, 8 }
					local a1, a2, a3 = 0, 0, 0
					for i = 1, #arr do a1 = a1 + arr[i] end
					for i = 1, #arr do a2 = arr[i] + a2 end
					for i = 1, 3 do a3 = a3 + arr[idx] end
					local hit = 0
					for i = 1, 20 do
						if i == 7 then
							hit = i
							break
						end
					end
					return s1, s2, s8, s3, s4, s5, s6, s7, a1, a2, a3, hit
				end
			]]
			local fornBc = assert(Parser.compile(fornSrc, { optimizationLevel = 2 })) :: string
			local s1, s2, s8, s3, s4, s5, s6, s7, a1, a2, a3, hit =
				assert(VM.loadBytecode(fornBc, { name = "=forn" }))()(3, 2)
			sert.eq(s1, 55)
			sert.eq(s2, 55)
			sert.eq(s8, 30)
			sert.eq(s3, 85)
			sert.eq(s4, 24)
			sert.eq(s5, 20)
			sert.eq(s6, 70)
			sert.eq(s7, 16)
			sert.eq(a1, 20)
			sert.eq(a2, 20)
			sert.eq(a3, 12)
			sert.eq(hit, 7)

			-- Error line fidelity: FORNPREP coercion error vs inlined body arithmetic error
			local errPrepSrc = "local a = 'bad'\nlocal s = 0\nfor i = a, 5 do\n\ts = s + i\nend\nreturn s"
			local okP, errP =
				pcall(assert(VM.loadBytecode(assert(Parser.compile(errPrepSrc, { optimizationLevel = 2 })) :: string, {
					name = "=ep",
				})))
			sert.eq(okP, false)
			sert.eq(string.find(tostring(errP), "ep:3:", 1, true) ~= nil, true)

			local errBodySrc = "local s: any = nil\nfor i = 1, 5 do\n\ts = s + i\nend\nreturn s"
			local okB, errB =
				pcall(assert(VM.loadBytecode(assert(Parser.compile(errBodySrc, { optimizationLevel = 2 })) :: string, {
					name = "=eb",
				})))
			sert.eq(okB, false)
			sert.eq(string.find(tostring(errB), "eb:3:", 1, true) ~= nil, true)

			-- 2. Specialized vararg closure + 3-op `{ ... }` pack fusion + isolation + recursion
			local varSrc = [[
				local function packSum(...)
					local t = { ... }
					local s = 0
					for i = 1, #t do s += t[i] end
					return s
				end
				local function packMutate(...)
					local t = { ... }
					t[1] = 999
					local u = { ... }
					return (t[1] or 0) + (u[1] or 0) + #u
				end
				local function recVar(...)
					local t = { ... }
					if #t <= 1 then return t[1] or 0 end
					return t[1] + recVar(table.unpack(t, 2))
				end
				local function recVarSingle(...)
					local a = ...
					if a == nil or a <= 0 then return 0 end
					return a + recVarSingle(a - 1)
				end
				local co = coroutine.create(function()
					return packSum(10, 20, 30)
				end)
				local _, coRes = coroutine.resume(co)
				return packSum(), packSum(1, 2, 3, 4), packMutate(10, 20), recVar(1, 2, 3, 4, 5) + recVarSingle(4) + coRes
			]]
			local varBc = assert(Parser.compile(varSrc, { optimizationLevel = 2 })) :: string
			local v0, v1, v2, v3 = assert(VM.loadBytecode(varBc))()
			sert.eq(v0, 0)
			sert.eq(v1, 10)
			sert.eq(v2, 1011)
			sert.eq(v3, 85)

			-- 3. Tail-return CALL C=0 + RETURN B=0 across 0, 1, 2, 3, 4, 5 returns + recursion (1 & 2 params)
			local tailSrc = [[
				local function r0() return end
				local function r1(x) return x + 1 end
				local function r2(x, y) return x + 1, y + 2 end
				local function r3(x) return x, x + 1, x + 2 end
				local function r4(x) return x, x + 1, x + 2, x + 3 end
				local function r5(x) return x, x + 1, x + 2, x + 3, x + 4 end
				local function f0() return r0() end
				local function f1(x) return r1(x) end
				local function f2(x, y) return r2(x, y) end
				local function f3(x) return r3(x) end
				local function f4(x) return r4(x) end
				local function f5(x) return r5(x) end
				local function fOpen(...) return r5(...) end
				local isEven, isOdd
				function isEven(n) if n == 0 then return 1 end return isOdd(n - 1) end
				function isOdd(n) if n == 0 then return 0 end return isEven(n - 1) end
				local function ack2(a, b)
					if a == 0 then return b + 1 end
					if b == 0 then return ack2(a - 1, 1) end
					return ack2(a - 1, ack2(a, b - 1))
				end
				local n0 = select("#", f0())
				local a1 = f1(41)
				local b1, b2 = f2(10, 20)
				local c1, c2, c3 = f3(1)
				local d1, d2, d3, d4 = f4(2)
				local e1, e2, e3, e4, e5 = f5(3)
				local o1, o2, o3, o4, o5 = fOpen(4)
				return n0, a1, b1 + b2, c1 + c2 + c3, d1 + d2 + d3 + d4, e1 + e2 + e3 + e4 + e5, o1 + o2 + o3 + o4 + o5, isEven(12), ack2(2, 3)
			]]
			local tailBc = assert(Parser.compile(tailSrc, { optimizationLevel = 2 })) :: string
			local n0, ta1, tb, tc, td, te, to, teven, tack = assert(VM.loadBytecode(tailBc))()
			sert.eq(n0, 0)
			sert.eq(ta1, 42)
			sert.eq(tb, 33)
			sert.eq(tc, 6)
			sert.eq(td, 14)
			sert.eq(te, 25)
			sert.eq(to, 30)
			sert.eq(teven, 1)
			sert.eq(tack, 9)

			-- 4. 4-parameter single-return closure factories (singleShot & non-singleShot) + GETGLOBAL/SETGLOBAL latch
			local fourSrc = [[
				local bias = 5
				local function clamp4(a, b, lo, hi)
					b = b or 1
					lo = lo or 0
					hi = hi or 100
					local v = a + b + bias
					if v < lo then return lo end
					if v > hi then return hi end
					return v
				end
				local function loop4(a, b, c, d)
					local s = a + b
					for i = 1, c do
						if i > d then break end
						s += i
					end
					return s
				end
				_G.__ouro_g_test = 0
				for i = 1, 20 do
					__ouro_g_test = (__ouro_g_test + i) % 1000
				end
				local gRes = __ouro_g_test
				_G.__ouro_g_test = nil
				return clamp4(10), clamp4(10, 20, 0, 25), loop4(1, 2, 10, 4), gRes
			]]
			local fourBc = assert(Parser.compile(fourSrc, { optimizationLevel = 2 })) :: string
			local f1r, f2r, f3r, gr = assert(VM.loadBytecode(fourBc))()
			sert.eq(f1r, 16)
			sert.eq(f2r, 25)
			sert.eq(f3r, 13)
			sert.eq(gr, 210)

			-- 5. Lifted 2-op & 3-op while headers + GETTABLEN/SETTABLEN pair fusion + nested while-with-break
			local whileSrc = [[
				local st = { 5, 0 }
				while st[1] > 0 do
					local n = st[1]
					st[1] = n - 1
					st[2] = (st[2] + n * 2) % 1000
				end
				local st2 = { 0 }
				while st2[1] < 4 do st2[1] = st2[1] + 1 end
				local st3 = { 3 }
				while st3[1] >= 1 do st3[1] = st3[1] - 1 end
				local st4 = { 0 }
				while st4[1] <= 3 do st4[1] = st4[1] + 1 end
				local rec = { n = 4, s = 0 }
				while rec.n > 0 do rec.s += rec.n; rec.n -= 1 end
				local rec2 = { n = 0 }
				while rec2.n < 3 do rec2.n += 1 end
				local parent = { 1, 1, 2, 3 }
				local x = 4
				while parent[x] ~= x do x = parent[x] end
				local y = 4
				while y ~= parent[y] do y = parent[y] end
				local eqArr = { 1, 1, 2 }
				local z, z2 = 1, 1
				local function eqTest(tgt)
					while eqArr[z] == tgt do z += 1 end
					while tgt == eqArr[z2] do z2 += 1 end
				end
				local tgtArg = ...
				eqTest(tgtArg)
				local found = 0
				for q = 1, 5 do
					local lo, hi = 1, 8
					while lo <= hi do
						local mid = (lo + hi) // 2
						if mid == q then found += mid; break
						elseif mid < q then lo = mid + 1
						else hi = mid - 1 end
					end
				end
				return st[2], st2[1], st3[1], st4[1], rec.s, rec2.n, x, y, z + z2, found
			]]
			local whileBc = assert(Parser.compile(whileSrc, { optimizationLevel = 2 })) :: string
			local w1, w2, w3, w4, w5, w6, wx, wy, wz, wf = assert(VM.loadBytecode(whileBc))(1)
			sert.eq(w1, 30)
			sert.eq(w2, 4)
			sert.eq(w3, 0)
			sert.eq(w4, 4)
			sert.eq(w5, 10)
			sert.eq(w6, 3)
			sert.eq(wx, 1)
			sert.eq(wy, 1)
			sert.eq(wz, 6)
			sert.eq(wf, 15)
		end
	)

	test("Direct VM custom 2-val iterator, upval latch accumulators, 2-ret global call, and 3-arg tail call", function()
		local src = [[
			function GTwo()
				return 10, 20
			end
			local function add3(a, b, c)
				return a + b + c
			end
			local function tail3(fn, a, b, c)
				return fn(a, b, c)
			end
			local function useGlobalTwo()
				local x, y = GTwo()
				return x + y
			end
			local function makeSingleUv()
				local acc = 0
				return function(n)
					for i = 1, n do
						acc = acc + i
					end
					return acc
				end
			end
			local function makeDualUv()
				local a, b = 1, 0
				return function(n)
					for i = 1, n do
						b = b + i
					end
					return a + b
				end
			end
			local function customIter(stopEarly)
				local data = { 10, 20, 30, 40 }
				local function gen(s, idx)
					local nxt = idx + 1
					local val = s[nxt]
					if val == nil then
						return nil, nil
					end
					return nxt, val
				end
				local sum = 0
				for k, v in gen, data, 0 do
					sum += k + v
					if stopEarly and k == 2 then
						return sum
					end
				end
				return sum
			end
			local function modLatch(n, step)
				local acc = 0
				for i = 1, n do
					acc = (acc + step) % 97
				end
				return acc
			end
			local s1 = makeSingleUv()
			local s2 = makeDualUv()
			return useGlobalTwo(),
				tail3(add3, 2, 3, 4),
				s1(5),
				s2(5),
				customIter(false),
				customIter(true),
				modLatch(10, 13)
		]]
		local bc = assert(Parser.compile(src, { optimizationLevel = 2 })) :: string
		local a, b, c, d, e, f, g = assert(VM.loadBytecode(bc))()
		sert.eq(a, 30)
		sert.eq(b, 9)
		sert.eq(c, 15)
		sert.eq(d, 16)
		sert.eq(e, 110)
		sert.eq(f, 33)
		sert.eq(g, (10 * 13) % 97)
	end)

	test("Direct VM deep pcall bridge (>=32), huge xpcall multret, and debug.info across pcall/xpcall", function()
		local src = [[
			local function leaf(mode)
				if mode == 0 then
					return
				elseif mode == 1 then
					return 11
				elseif mode == 2 then
					return 11, 22
				elseif mode == 3 then
					return 11, 22, 33, 44
				else
					error("deep_boom")
				end
			end
			local function nest(depth, mode)
				if depth <= 0 then
					return pcall(leaf, mode)
				end
				local ok, a, b, c, d, e = pcall(nest, depth - 1, mode)
				if not ok then
					return false, a
				end
				return a, b, c, d, e
			end
			local ok0 = nest(33, 0)
			local ok1, v1 = nest(33, 1)
			local ok2, v2a, v2b = nest(33, 2)
			local ok3, v3a, v3b, v3c, v3d = nest(33, 3)
			local okE, errE = nest(33, 4)

			local big = table.create(4005, 7)
			local function retBig()
				return table.unpack(big, 1, 4005)
			end
			local xok, x1, x2 = xpcall(retBig, function(e)
				return e
			end)
			local xcnt = select("#", xpcall(retBig, function(e)
				return e
			end))

			local infoSeen = 0
			local function probe()
				for lvl = 1, 6 do
					local name = debug.info(lvl, "n")
					if name ~= nil then
						infoSeen += 1
					end
				end
				return infoSeen
			end
			local pok, pInfo = pcall(probe)
			local xpok, xpInfo = xpcall(probe, function(e)
				return e
			end)

			return ok0,
				ok1 and v1 == 11,
				ok2 and v2a == 11 and v2b == 22,
				ok3 and v3a == 11 and v3b == 22 and v3c == 33 and v3d == 44,
				(not okE) and (string.find(tostring(errE), "deep_boom", 1, true) ~= nil),
				xok and x1 == 7 and x2 == 7 and xcnt == 4006,
				pok and pInfo > 0 and xpok and xpInfo > 0
		]]
		local bc = assert(Parser.compile(src, { optimizationLevel = 2 })) :: string
		local r1, r2, r3, r4, r5, r6, r7 = assert(VM.loadBytecode(bc))()
		sert.eq(r1, true)
		sert.eq(r2, true)
		sert.eq(r3, true)
		sert.eq(r4, true)
		sert.eq(r5, true)
		sert.eq(r6, true)
		sert.eq(r7, true)

		-- Fresh Tier-1 module hitting invokeDirectBridge error path on first bridge entry
		local bridgeErrBc = assert(Parser.compile(
			[[
				local function nest(d)
					if d <= 0 then
						error("bridge_err")
					end
					local ok, a, b = pcall(nest, d - 1)
					if not ok then
						return false, a
					end
					return a, b
				end
				return nest(33)
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local bok, berr = assert(VM.loadBytecode(bridgeErrBc))()
		sert.eq(bok, false)
		expect(string.find(tostring(berr), "bridge_err", 1, true) ~= nil, tostring(berr))

		-- Tier-2 ThreadedCold LBF_TABLE_CREATE fast path (with maxTableSize, without maxMemoryBytes)
		local tcBc = assert(Parser.compile(
			[[
				local a = table.create(8)
				local b = table.create(-0.5)
				local okOver = pcall(table.create, 50)
				return type(a) == "table" and type(b) == "table", okOver
			]],
			{ optimizationLevel = 2 }
		)) :: string
		local tcOk, tcOver = assert(VM.loadBytecode(tcBc, {
			instructionLimit = 50000,
			resourceLimits = { maxTableSize = 16 },
		}))()
		sert.eq(tcOk, true)
		sert.eq(tcOver, false)

		-- CompileParser unary simple expressions & TypeParser compileTypeMode prefixed/grouped types
		local cpBc = assert(Parser.compile(
			[[
				local obj = { v = 5 }
				local neg = -42
				local negField = -obj.v
				local negParen = -(1 + 2)
				return neg + negField + negParen
			]],
			{ optimizationLevel = 2 }
		)) :: string
		sert.eq(assert(VM.loadBytecode(cpBc))(), -50)

		local tpBc = assert(Parser.compile(
			[[
				type Box<T> = { value: T }
				local x: Mod.Foo = 1
				local y: Box<(number) | string> = { value = x }
				local z: Box<(number) & number> = { value = x }
				local w: typeof(x) = 2
				return y.value + z.value + w
			]],
			{ optimizationLevel = 2, typeInfoLevel = 1, parse = { profile = "upstream" } }
		)) :: string
		sert.eq(assert(VM.loadBytecode(tpBc))(), 4)
	end)

	test("Tier-3 Dispatch DUPCLOSURE caching across LCT_VAL/REF/UPVAL and Tier-2 NAMECALL/GETGLOBAL paths", function()
		local dupSrc = [[
			local function makeAll(imm, mut)
				local out = 0
				for i = 1, 2 do
					local localImm = imm
					local localMut = i
					local function fVal()
						return localImm
					end
					local function fRef()
						localMut += 1
						return localMut
					end
					local function fUvImm()
						return imm
					end
					local function fUvMut()
						mut += 1
						return mut
					end
					out += fVal() + fRef() + fUvImm() + fUvMut()
				end
				return out
			end
			local a = makeAll(10, 0)
			local b = makeAll(10, 0)
			local c = makeAll(0, 5)
			local d = makeAll(-0, 5)
			return a, b, c, d
		]]
		local dupBc = assert(Parser.compile(dupSrc, { optimizationLevel = 2 })) :: string
		local lines = 0
		local a, b, c, d = assert(VM.loadBytecode(dupBc, {
			onLine = function()
				lines += 1
			end,
		}))()
		sert.eq(a, 48)
		sert.eq(b, 48)
		sert.eq(c, 18)
		sert.eq(d, 18)
		expect(lines > 0)

		local ncSrc = [[
			local missing = NONEXISTENT_GLOBAL_FOR_TEST
			local mt = {
				__index = {
					viaMt = function(self, x)
						return self.v + x
					end,
				},
			}
			local obj = setmetatable({ v = 10 }, mt)
			local directObj = {
				v = 20,
				directFn = function(self, x)
					return self.v + x
				end,
			}
			return missing == nil, obj:viaMt(5), directObj:directFn(7)
		]]
		local ncBc = assert(Parser.compile(ncSrc, { optimizationLevel = 2 })) :: string
		local rawEnv = setmetatable({ setmetatable = setmetatable }, nil)
		local okNil, vMt, vDir = assert(VM.loadBytecode(ncBc, {
			env = rawEnv,
			instructionLimit = 50000,
			resourceLimits = false,
		}))()
		sert.eq(okNil, true)
		sert.eq(vMt, 15)
		sert.eq(vDir, 27)
	end)
end)

if not sert._bundled then
	return sert.run(sert.parseCliArgs(...))
end
return nil
