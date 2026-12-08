--!strict
-- Executable formal invariant verification harness bound directly to live Ouro modules.
-- Runs under both interpreter (`luau`) and native codegen (`luau --codegen`).

local Bytecode = require("../../src/Bytecode")
local BytecodeCodec = require("../../src/BytecodeCodec")
local BytecodeDefs = require("../../src/BytecodeDefs")
local BytecodeDisassembler = require("../../src/BytecodeDisassembler")
local Compiler = require("../../src/Compiler")
local HostEnv = require("../../src/VM/HostEnv")
local Ouro = require("../../")
local Parser = require("../../src/Parser")
local VM = require("../../src/VM")

local Opcodes = BytecodeDefs.Opcodes
local Tags = BytecodeDefs.Tags
local hostGetfenv: any = HostEnv.getfenv

local passed = 0
local failed = 0
local failures: { string } = {}

local function checkTheorem(id: string, fn: () -> ())
	local ok, err = (pcall :: any)(fn)
	if ok then
		passed += 1
		print(string.format("[PASS] %s", id))
	else
		failed += 1
		local msg = string.format("[FAIL] %s: %s", id, tostring(err))
		table.insert(failures, msg)
		print(msg)
	end
end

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

local function makeProto(code: { number }, maxstack: number, kTypes: { number }?, kValues: { any }?): any
	return {
		id = 0,
		maxstacksize = maxstack,
		numparams = 0,
		nups = 0,
		isvararg = false,
		flags = 0,
		code = code,
		kTypes = kTypes or {},
		kValues = kValues or {},
		p = {},
		linedefined = 1,
	}
end

local function makeModule(proto: any): any
	return {
		version = Tags.LBC_VERSION_TARGET,
		typesversion = Tags.LBC_TYPE_VERSION_TARGET,
		strings = {},
		mainid = 0,
		protos = { proto },
	}
end

checkTheorem("LIVE-1 VOP_CONCAT fast path budget monotonicity (no exponential bypass)", function()
	local ok, res = Ouro.run(
		[[
		local steps = 0
		local leaf = setmetatable({}, {
			__concat = function()
				for i = 1, 15 do steps += 1 end
				return "ok"
			end
		})
		local mid = setmetatable({}, {
			__concat = function()
				for j = 1, 15 do local _ = leaf .. "a" end
				return "ok"
			end
		})
		for k = 1, 15 do local _ = mid .. "a" end
		return steps
	]],
		{ instructionLimit = 250, resourceLimits = false }
	)
	assert(not ok, "expected instruction limit abort, got ok=" .. tostring(ok) .. " res=" .. tostring(res))
	assert(string.find(tostring(res), "instruction limit", 1, true) ~= nil, "unexpected error: " .. tostring(res))
end)

checkTheorem("LIVE-2a Host wrapper isolation after Sandbox:set on already-loaded chunk", function()
	local sb = Ouro.sandbox({ preset = "trusted" })
	local loaded = assert(sb:load("return function() local b = box; return b.fn, b.fn(0) end"))
	local guestFn = loaded()
	sb:set("box", { fn = hostGetfenv })
	local ok, fn, env0 = pcall(guestFn)
	if ok then
		assert(fn ~= hostGetfenv, "raw host getfenv leaked via Sandbox:set after :load()")
		assert(env0 ~= hostGetfenv(0), "host environment escaped via raw getfenv(0)!")
	end
end)

checkTheorem("LIVE-2b Host wrapper isolation across cross-context VM calls & returns", function()
	local env1 = VM.createEnvironment()
	local env2 = VM.createEnvironment({ box = { fn = hostGetfenv } })
	local f1 = assert(Ouro.load("return function(b) return b.fn, b.fn(0) end", { env = env1 }))()
	local f2 = assert(Ouro.load("return function(cb) return cb(box) end", { env = env2 }))()
	local ok, fn2, env02 = pcall(f2, f1)
	if ok then
		assert(fn2 ~= hostGetfenv, "raw host getfenv leaked across cross-context call!")
		assert(env02 ~= hostGetfenv(0), "host environment escaped across cross-context call!")
	end

	-- Reverse direction: return tainted table from env2 to clean env1
	local getter = assert(Ouro.load("return function() return box end", { env = env2 }))()
	local caller = assert(
		Ouro.load("local g = ...; return function() local b = g(); return b.fn, b.fn(0) end", { env = env1 })
	)(getter)
	local ok3, fn3, env03 = pcall(caller)
	if ok3 then
		assert(fn3 ~= hostGetfenv, "raw host getfenv leaked across cross-context return!")
		assert(env03 ~= hostGetfenv(0), "host environment escaped across cross-context return!")
	end
end)

checkTheorem("LIVE-3 Verifier rejects LOP_CONCAT b == c (no OOB stack read)", function()
	local proto = makeProto({
		encodeAD(Opcodes.LOP_LOADK, 0, 0),
		encodeAD(Opcodes.LOP_LOADK, 1, 1),
		encodeABC(Opcodes.LOP_CONCAT, 0, 0, 0),
		encodeABC(Opcodes.LOP_RETURN, 0, 2, 0),
	}, 2, { Tags.LBC_CONSTANT_STRING, Tags.LBC_CONSTANT_STRING }, { "hi", "OOB" })
	local mod = makeModule(proto)
	local ok, err = Bytecode.verify(mod)
	assert(not ok, "Verifier MUST reject LOP_CONCAT with b == c; err=" .. tostring(err))
end)

checkTheorem("LIVE-4 ResourceLimits.maxTableSize enforced on VOP_SETTABLE*", function()
	local ok1, res1 = Ouro.run("local t = {} for i = 1, 50 do t[i] = i end return #t", {
		resourceLimits = { maxTableSize = 10 },
	})
	assert(not ok1, "expected maxTableSize abort on SETTABLE, got ok=" .. tostring(ok1) .. " res=" .. tostring(res1))

	local ok2, res2 = Ouro.run(
		[[
		local t = {}
		t.a=1 t.b=2 t.c=3 t.d=4 t.e=5 t.f=6
		return t.f
	]],
		{
			resourceLimits = { maxTableSize = 3 },
		}
	)
	assert(not ok2, "expected maxTableSize abort on SETTABLEKS, got ok=" .. tostring(ok2) .. " res=" .. tostring(res2))

	local ok3, res3 = Ouro.run(
		[[
		local t = {}
		t[1]=1 t[2]=2 t[3]=3 t[4]=4 t[5]=5
		return #t
	]],
		{
			resourceLimits = { maxTableSize = 3 },
		}
	)
	assert(not ok3, "expected maxTableSize abort on SETTABLEN, got ok=" .. tostring(ok3) .. " res=" .. tostring(res3))
end)

checkTheorem("LIVE-5 FORNLOOP non-number error reports exact line & syncs budget", function()
	local proto = makeProto({
		encodeABC(Opcodes.LOP_NOP, 0, 0, 0),
		encodeABC(Opcodes.LOP_NOP, 0, 0, 0),
		encodeAD(Opcodes.LOP_FORNLOOP, 0, -1),
		encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
	}, 4)
	proto.numparams = 3
	proto.linegaplog2 = 0
	proto.lineData = "\0\0\0\0" .. string.pack("<iiii", 10, 10, 10, 10)
	local mod = makeModule(proto)
	local fn = assert(VM.loadProto(mod, { name = "=forn_test" }))
	local ok, err = (pcall :: any)(fn, 10, "not_a_number", 1)
	assert(not ok, "expected FORNLOOP type error")
	assert(string.find(tostring(err), ":30:", 1, true) ~= nil, "expected error at line 30, got: " .. tostring(err))
end)

checkTheorem(
	"LIVE-6 VOP_NAMECALL_CALL invokes __index once on missing method (unguarded == guarded == host)",
	function()
		local src = [[
		local n = 0
		local t = setmetatable({}, {
			__index = function()
				n += 1
				if n == 2 then return function() return "BAD" end end
				return nil
			end
		})
		local ok, err = pcall(function() return t:missing() end)
		return ok, n, tostring(err)
	]]
		local fnFast = assert(Ouro.load(src))
		local okF, nF, errF = fnFast()
		local fnGuard = assert(Ouro.load(src, { instructionLimit = 10000 }))
		local okG, nG, errG = fnGuard()
		assert(
			okF == false and nF == 1,
			string.format("unguarded diverged: ok=%s n=%s err=%s", tostring(okF), tostring(nF), tostring(errF))
		)
		assert(
			okG == false and nG == 1,
			string.format("guarded diverged: ok=%s n=%s err=%s", tostring(okG), tostring(nG), tostring(errG))
		)
	end
)

checkTheorem("LIVE-7 VOP_SETTABLEKS and VOP_SETGLOBAL report exact line in unguarded mode", function()
	local src1 = "local t = table.freeze({})\nlocal a = 1\nlocal b = 2\nlocal c = 3\nt.x = 42\n"
	local fn1 = assert(Ouro.load(src1, { name = "=setks_line" }))
	local ok1, err1 = pcall(fn1)
	assert(not ok1 and string.find(tostring(err1), ":5:", 1, true) ~= nil, "SETTABLEKS wrong line: " .. tostring(err1))

	local roEnv = VM.createEnvironment(nil, { readOnly = true })
	local src2 = "local a = 1\nlocal b = 2\nlocal c = 3\nmyGlob = 42\n"
	local fn2 = assert(Ouro.load(src2, { name = "=setglob_line", env = roEnv }))
	local ok2, err2 = pcall(fn2)
	assert(not ok2 and string.find(tostring(err2), ":4:", 1, true) ~= nil, "SETGLOBAL wrong line: " .. tostring(err2))
end)

checkTheorem("LIVE-8 ResourceLimits.maxMemoryBytes charges positive overhead for zero-size allocations", function()
	local okT = Ouro.run("local a = {} for i = 1, 200 do a[i] = table.create(0) end return #a", {
		resourceLimits = { maxMemoryBytes = 128 },
	})
	assert(not okT, "table.create(0) bypassed maxMemoryBytes = 128")

	local okB = Ouro.run("local a = {} for i = 1, 200 do a[i] = buffer.create(0) end return #a", {
		resourceLimits = { maxMemoryBytes = 128 },
	})
	assert(not okB, "buffer.create(0) bypassed maxMemoryBytes = 128")
end)

checkTheorem("LIVE-9 BytecodeDisassembler rejects unbounded/non-finite proto.nups", function()
	local proto = makeProto({ encodeABC(Opcodes.LOP_RETURN, 0, 1, 0) }, 2)
	proto.nups = 1e9
	proto.upvalues = {}
	local mod = makeModule(proto)
	local out, err = BytecodeDisassembler.disassemble(mod, Bytecode.DumpFlags.Locals)
	assert(out == nil and err ~= nil, "Disassembler accepted nups = 1e9 without error!")

	proto.nups = math.huge
	local out2, err2 = BytecodeDisassembler.disassemble(mod, Bytecode.DumpFlags.Locals)
	assert(out2 == nil and err2 ~= nil, "Disassembler accepted nups = math.huge without error!")
end)

checkTheorem("LIVE-10 Deep-frozen ProtoModule cache enforces frozen p.locvars", function()
	local bc = assert(Compiler.compile("local x = 1; return x", { debugLevel = 2, optimizationLevel = 0 }))
	local mod: any = assert(BytecodeCodec.deserializeMutable(bc))
	local function freezeExceptLocvars(tbl: any, skipKey: string?)
		if type(tbl) ~= "table" or table.isfrozen(tbl) then
			return
		end
		for k, v in tbl do
			if k ~= skipKey then
				freezeExceptLocvars(v, skipKey)
			end
		end
		table.freeze(tbl)
	end
	local lv = mod.protos[1].locvars
	assert(lv ~= nil and #lv >= 1, "expected locvars in debugLevel=2 proto")
	freezeExceptLocvars(mod, "locvars")
	assert(not table.isfrozen(lv[1]), "locvars[1] should remain unfrozen for this test")
	local fn1 = assert(VM.loadProto(mod))
	assert(fn1() == 1)
	-- Mutating an unfrozen locvar entry to an invalid non-string MUST be caught on reload,
	-- proving isDeepFrozenModule did NOT cache the partially frozen module.
	lv[1].varname = 123
	local fn2, err2 = VM.loadProto(mod)
	assert(fn2 == nil and type(err2) == "string", "mutated unfrozen locvar must be re-verified and rejected")
	assert(string.find(err2 :: string, "malformed proto header", 1, true) ~= nil, "unexpected err: " .. tostring(err2))
end)

checkTheorem("LIVE-11 Live BytecodeCodec ABC/AD/AE/ImportId & serialize/deserialize isomorphism", function()
	for _, d in { -32768, -32767, -1, 0, 1, 32766, 32767 } do
		local w = encodeAD(Opcodes.LOP_JUMP, 42, d)
		assert(BytecodeCodec.insnOp(w) == Opcodes.LOP_JUMP)
		assert(BytecodeCodec.insnA(w) == 42)
		assert(BytecodeCodec.insnD(w) == d)
	end
	local samples = {
		"return 1 + 2",
		"local function f(x, y) return x * y + 1 end return f(6, 7)",
		"local t = { a = 1, b = { 2, 3 } } return t.a + t.b[2]",
	}
	for _, src in samples do
		for opt = 0, 2 do
			local bc = assert(Compiler.compile(src, { optimizationLevel = opt }))
			local pm = assert(BytecodeCodec.deserialize(bc))
			local bc2 = assert(BytecodeCodec.serialize(pm))
			local pm2 = assert(BytecodeCodec.deserialize(bc2))
			assert(#pm.protos == #pm2.protos)
			assert(#pm.protos[1].code == #pm2.protos[1].code)
			local f1 = assert(VM.loadBytecode(bc))
			local f2 = assert(VM.loadBytecode(bc2))
			assert(f1() == f2())
		end
	end
end)

checkTheorem("LIVE-12 Live Lexer lossless tape & position<->offset bijection on edge inputs", function()
	local cases = {
		"",
		"\n",
		"\r",
		"\r\n",
		"\0",
		"a\r\nb\nc\0d",
		"local x = 'é'\n--[=[hello\r\n\0world]=]\nreturn x",
		"local bad = `unterminated {",
	}
	for _, src in cases do
		local res = Parser.parse(src, { lossless = true })
		assert(res:reconstruct() == src, "lossless reconstruct failed for " .. string.format("%q", src))
		local len = #src
		for off = 0, len do
			local line, col = res:position(off)
			assert(res:offset(line, col) == off, string.format("bijection failed at off=%d", off))
		end
	end
end)

checkTheorem("LIVE-13 Env-write taint closure across SETGLOBAL, SETTABLEKS, and rawset", function()
	for _, case in
		{
			{ label = "SETGLOBAL", writeSrc = "return function(box) shared = box end" },
			{ label = "SETTABLEKS", writeSrc = "return function(box) _G.shared = box end" },
			{ label = "rawset", writeSrc = "return function(box) rawset(_G, 'shared', box) end" },
		}
	do
		local env = VM.createEnvironment()
		local reader = assert(Ouro.load("return function() return shared.fn, shared.fn(0) end", { env = env }))()
		local writer = assert(Ouro.load(case.writeSrc, { env = env }))()
		writer({ fn = hostGetfenv })
		local ok, fn, env0 = pcall(reader)
		if ok then
			assert(fn ~= hostGetfenv, "raw host getfenv leaked via " .. case.label)
			assert(env0 ~= hostGetfenv(0), "host env escaped via " .. case.label)
		end
	end
end)

checkTheorem("LIVE-14 Host iterator FORGLOOP and userdata.__index cannot leak raw getfenv", function()
	local hostIter = function()
		return function(_s: any, k: any): (any, any)
			if k == nil then
				return 1, hostGetfenv
			end
			return nil, nil
		end,
			nil,
			nil
	end
	local ok1, f1, e1 = Ouro.run("for _, f in iter() do return f, f(0) end", {
		preset = "trusted",
		globals = { iter = hostIter },
	})
	if ok1 then
		assert(f1 ~= hostGetfenv, "raw host getfenv leaked via host iterator FORGLOOP")
		assert(e1 ~= hostGetfenv(0), "host env escaped via host iterator FORGLOOP")
	end

	local u = (newproxy :: any)(true)
	getmetatable(u).__index = { fn = hostGetfenv }
	local ok2, f2, e2 = Ouro.run("local f = u.fn; return f, f(0)", {
		preset = "trusted",
		globals = { u = u },
	})
	if ok2 then
		assert(f2 ~= hostGetfenv, "raw host getfenv leaked via userdata.__index")
		assert(e2 ~= hostGetfenv(0), "host env escaped via userdata.__index")
	end
end)

checkTheorem("LIVE-15 coroutine.create(rawset) and coroutine.create(buffer.create) enforce resource limits", function()
	local ok1, res1 = Ouro.run(
		[[
		local t = {}
		for i = 1, 20 do
			local co = coroutine.create(rawset)
			local ok, err = coroutine.resume(co, t, i, i)
			if not ok then
				error(err)
			end
		end
		return #t
	]],
		{ resourceLimits = { maxTableSize = 5 } }
	)
	assert(not ok1, "coroutine.create(rawset) bypassed maxTableSize: " .. tostring(res1))

	local ok2, res2 = Ouro.run(
		[[
		local co = coroutine.create(buffer.create)
		local ok, res = coroutine.resume(co, 1024)
		if not ok then
			error(res)
		end
		return res
	]],
		{ resourceLimits = { maxMemoryBytes = 128, maxBufferSize = 10_000 } }
	)
	assert(not ok2, "coroutine.create(buffer.create) bypassed maxMemoryBytes: " .. tostring(res2))
end)

checkTheorem("LIVE-16 PatternMatch.gsub empty-capture large replacement triggers pattern step budget", function()
	local ok, res = Ouro.run('return string.gsub("a", "()", string.rep("%0", 200))', {
		resourceLimits = { maxPatternSteps = 20, maxStringLength = 100_000 },
	})
	assert(not ok, "expected pattern step limit abort on empty-capture gsub, got: " .. tostring(res))
	assert(
		string.find(tostring(res), "pattern", 1, true) ~= nil,
		"expected pattern limit error, got: " .. tostring(res)
	)
end)

checkTheorem("LIVE-17 isSafeFornLoop rejects pre-loop CAPTURE LCT_REF and non-inline FASTCALL bypasses", function()
	local mutatorProto = makeProto({
		encodeAD(Opcodes.LOP_LOADK, 0, 0),
		encodeABC(Opcodes.LOP_SETUPVAL, 0, 0, 0),
		encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
	}, 2, { Tags.LBC_CONSTANT_STRING }, { "boom" })
	mutatorProto.nups = 1

	local loopProto = makeProto({
		encodeAD(Opcodes.LOP_LOADN, 0, 10),
		encodeAD(Opcodes.LOP_LOADN, 1, 1),
		encodeAD(Opcodes.LOP_LOADN, 2, 1),
		encodeAD(Opcodes.LOP_NEWCLOSURE, 3, 0),
		encodeABC(Opcodes.LOP_CAPTURE, BytecodeDefs.Captures.LCT_REF, 0, 0),
		encodeAD(Opcodes.LOP_FORNPREP, 0, 3),
		encodeABC(Opcodes.LOP_MOVE, 4, 3, 0),
		encodeABC(Opcodes.LOP_CALL, 4, 1, 1),
		encodeAD(Opcodes.LOP_FORNLOOP, 0, -3),
		encodeABC(Opcodes.LOP_RETURN, 0, 1, 0),
	}, 6)
	loopProto.id = 1
	loopProto.p = { 0 }
	loopProto.linegaplog2 = 0
	loopProto.lineData = string.rep("\0", 10) .. string.pack("<iiiiiiiiii", 10, 10, 10, 10, 10, 10, 10, 10, 10, 10)

	local mod = {
		version = Tags.LBC_VERSION_TARGET,
		typesversion = Tags.LBC_TYPE_VERSION_TARGET,
		strings = {},
		mainid = 1,
		protos = { mutatorProto, loopProto },
	}
	local fn = assert(VM.loadProto(mod, { name = "=forn_cap" }))
	local okCap, errCap = (pcall :: any)(fn)
	assert(not okCap, "expected FORNLOOP_SLOW type error after pre-loop CAPTURE LCT_REF mutation")
	assert(
		string.find(tostring(errCap), ":90:", 1, true) ~= nil,
		"expected FORNLOOP error at line 90, got: " .. tostring(errCap)
	)

	local okFc, errFc = Ouro.run(
		[[
		math = {
			abs = function(x)
				local s = 0
				for j = 1, 50 do
					s += j
				end
				return s + x
			end,
		}
		for i = 1, 100 do
			math.abs(i)
		end
	]],
		{ instructionLimit = 500, resourceLimits = false }
	)
	assert(not okFc, "expected instructionLimit abort inside FORNLOOP with non-inline FASTCALL fallback")
	assert(
		string.find(tostring(errFc), "instruction limit", 1, true) ~= nil,
		"expected instruction limit error, got: " .. tostring(errFc)
	)
end)

print(string.format("\nLIVE INVARIANT SUMMARY: %d passed, %d failed", passed, failed))
if failed > 0 then
	error(string.format("%d live invariant theorem(s) failed", failed), 0)
end
