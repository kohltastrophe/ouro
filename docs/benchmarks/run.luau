--!optimize 2
-- Portable comparative benchmark suite for Ouro:
-- 9 categories (~186 workloads), 18 anti-gaming semantic perturbation pairs,
-- real-source + synthetic O2 compilation (with byte-parity vs luau-compile 0.750),
-- bytecode deserialize/load, and cold startup across:
--   Host Luau, Ouro, Ouro (guarded), LuauCompila VM, LuauCompila BakedVM, Finu, and LuauCeption.
--
-- Run directly with `luau -O2 docs/benchmarks/run.luau` for human tables,
-- or invoke via `docs/benchmarks/bench.py` (`--verify`, `--anti-game`, `--quick`, `--json`).

local function tryRequire(mod: string): (boolean, any)
	return pcall(require, mod)
end

local okOuro, Ouro = tryRequire("@ouro")
if not okOuro then
	Ouro = require("../../")
end

local VM = Ouro.VM
local Compiler = Ouro.Compiler
local LexerOk, Lexer = tryRequire("@ouro/src/Internal/Lexer")
local ParserOk, Parser = tryRequire("@ouro/src/Internal/Parser")
local CodecOk, BytecodeCodec = tryRequire("@ouro/src/Internal/BytecodeCodec")
local DefsOk, BytecodeDefs = tryRequire("@ouro/src/Internal/BytecodeDefs")
if not LexerOk then
	Lexer = require("../../src/Internal/Lexer")
end
if not ParserOk then
	Parser = require("../../src/Internal/Parser")
end
if not CodecOk then
	BytecodeCodec = require("../../src/Internal/BytecodeCodec")
end
if not DefsOk then
	BytecodeDefs = require("../../src/Internal/BytecodeDefs")
end

local Workloads = require("./workloads")
local okInputs, StagedInputs: any = tryRequire("./_bench_inputs")
local okCompila, Compila: any = tryRequire("@luaucompila")
local okCompilaBaked, CompilaBaked: any = tryRequire("@luaucompila_baked")
local okFinu, Finu: any = tryRequire("@finu")
local okLc, LC: any = tryRequire("@lc/Full")
local coldSrc = "local s = 0; for i = 1, 1000 do s += i end; return s"
local precompiledLcColdBc: string? = if okLc then select(2, pcall(LC.luau_compile, coldSrc, 2, 1, 0, 0)) else nil
if type(precompiledLcColdBc) ~= "string" then
	precompiledLcColdBc = nil
end

local cliArgs = { ... }
local jsonMode = false
local verifyMode = false
local antiGameMode = false
local quickMode = false
local skipBaked = false
for _, a in cliArgs do
	if a == "--json" then
		jsonMode = true
	elseif a == "--verify" then
		verifyMode = true
	elseif a == "--anti-game" then
		antiGameMode = true
	elseif a == "--quick" then
		quickMode = true
	elseif a == "--no-baked" then
		skipBaked = true
	end
end
if skipBaked then
	okCompilaBaked = false
	CompilaBaked = nil
end

local refBytecodes: { [string]: string } = if okInputs and type(StagedInputs.refBytecodes) == "table"
	then StagedInputs.refBytecodes
	else {}

local function nowMs(): number
	return os.clock() * 1000
end

local function sampleStats(samples: { number }): (number, number)
	table.sort(samples)
	local n = #samples
	local p50 = if n % 2 == 1 then samples[(n + 1) // 2] else (samples[n // 2] + samples[n // 2 + 1]) * 0.5
	return p50, samples[1]
end

local function bench(iters: number, warmup: number, fn: () -> ()): (number, number)
	for _ = 1, warmup do
		fn()
	end
	local times = table.create(iters)
	for i = 1, iters do
		local t0 = nowMs()
		fn()
		times[i] = nowMs() - t0
	end
	return sampleStats(times)
end

local function makeCorpus(unit: string, targetBytes: number): string
	local reps = math.max(1, math.floor((targetBytes - 3) / #unit))
	local s = string.rep(unit, reps)
	if #s < targetBytes then
		s ..= "--" .. string.rep("x", targetBytes - #s - 3) .. "\n"
	end
	return s
end

local function firstLine(err: any): string
	local s = tostring(err)
	return string.match(s, "[^\r\n]+") or s
end

local function makeStdEnv(): { [string]: any }
	local env: { [string]: any } = {
		assert = assert,
		error = error,
		getmetatable = getmetatable,
		ipairs = ipairs,
		next = next,
		pairs = pairs,
		pcall = pcall,
		rawequal = rawequal,
		rawget = rawget,
		rawlen = rawlen,
		rawset = rawset,
		select = select,
		setmetatable = setmetatable,
		tonumber = tonumber,
		tostring = tostring,
		type = type,
		typeof = typeof,
		unpack = table.unpack,
		xpcall = xpcall,
		bit32 = bit32,
		buffer = buffer,
		coroutine = coroutine,
		math = math,
		string = string,
		table = table,
		utf8 = utf8,
		vector = vector,
	}
	env._G = env
	return env
end

local LOP_NOP = BytecodeDefs.Opcodes.LOP_NOP
local LOP_CALL = BytecodeDefs.Opcodes.LOP_CALL
local LOP_CALLFB = BytecodeDefs.Opcodes.LOP_CALLFB
local LOP_FASTPCALL = BytecodeDefs.Opcodes.LOP_FASTPCALL
local LOP_FASTCALL = BytecodeDefs.Opcodes.LOP_FASTCALL
local LOP_FASTCALL1 = BytecodeDefs.Opcodes.LOP_FASTCALL1
local LOP_FASTCALL2 = BytecodeDefs.Opcodes.LOP_FASTCALL2
local LOP_FASTCALL2K = BytecodeDefs.Opcodes.LOP_FASTCALL2K
local LOP_FASTCALL3 = BytecodeDefs.Opcodes.LOP_FASTCALL3
local OP_LENGTHS = BytecodeDefs.opLengths

-- Lower 0.750 v14 bytecode to Luau v9 for Finu (`BYTECODE_VERSION = 9`, `TYPE_VERSION = 3`).
local function toFinuBuffer(bc: string): buffer
	local pm = assert(BytecodeCodec.deserialize(bc))
	local v9Protos = table.create(#pm.protos)
	for pi, proto in pm.protos do
		local code = table.clone(proto.code)
		local i = 1
		local n = #code
		while i <= n do
			local word = code[i]
			local op = bit32.band(word, 0xff)
			local step = OP_LENGTHS[op] or 1
			if op == LOP_CALLFB then
				code[i] = bit32.bor(bit32.band(word, 0xffffff00), LOP_CALL)
				code[i + 1] = LOP_NOP
			elseif op == LOP_FASTPCALL then
				code[i] = LOP_NOP
			elseif
				(
					op == LOP_FASTCALL
					or op == LOP_FASTCALL1
					or op == LOP_FASTCALL2
					or op == LOP_FASTCALL2K
					or op == LOP_FASTCALL3
				) and bit32.band(bit32.rshift(word, 8), 0xff) > 93
			then
				-- NOP post-v9 builtin fastcalls (e.g. LBF_TABLE_CREATE=133, LBF_TABLE_CLEAR=134) so execution falls through to standard CALL.
				code[i] = LOP_NOP
				if step == 2 then
					code[i + 1] = LOP_NOP
				end
			end
			i += step
		end
		local v9Proto = table.clone(proto)
		v9Proto.code = code
		v9Protos[pi] = v9Proto
	end
	local v9Mod = table.clone(pm)
	v9Mod.version = 9
	v9Mod.protos = v9Protos
	local v9Bc = assert(BytecodeCodec.serialize(v9Mod))
	return buffer.fromstring(v9Bc)
end

local function loadCompilaMachine(machine: any, bc: string): () -> any
	local settings = machine.NewSettings()
	settings.VectorCtor = vector.create
	settings.VectorSize = 3
	local main = machine.Load(bc, makeStdEnv(), settings)
	return main()
end

local function getWorkloadBytecode(id: string, src: string): string
	local ref = refBytecodes[id]
	if type(ref) == "string" and #ref > 0 then
		return ref
	end
	return assert(Ouro.compile(src, { optimizationLevel = 2, debugLevel = 1 }))
end

local function encodeJson(val: any): string
	local t = type(val)
	if t == "nil" then
		return "null"
	elseif t == "boolean" then
		return if val then "true" else "false"
	elseif t == "number" then
		if val ~= val or val == math.huge or val == -math.huge then
			return "null"
		end
		return string.format("%.6g", val)
	elseif t == "string" then
		local escaped = val:gsub('[%c\\"]', function(ch)
			if ch == "\\" then
				return "\\\\"
			elseif ch == '"' then
				return '\\"'
			elseif ch == "\n" then
				return "\\n"
			elseif ch == "\r" then
				return "\\r"
			elseif ch == "\t" then
				return "\\t"
			end
			return string.format("\\u%04x", string.byte(ch))
		end)
		return '"' .. escaped .. '"'
	elseif t == "table" then
		local n = #val
		local isArray = true
		local count = 0
		for _ in val do
			count += 1
		end
		if count ~= n or n == 0 then
			isArray = false
		end
		if isArray then
			local items = table.create(n)
			for i = 1, n do
				items[i] = encodeJson(val[i])
			end
			return "[" .. table.concat(items, ",") .. "]"
		end
		local keys = {}
		for k in val do
			table.insert(keys, tostring(k))
		end
		table.sort(keys)
		local pairsOut = table.create(#keys)
		for i, k in keys do
			pairsOut[i] = encodeJson(k) .. ":" .. encodeJson(val[k])
		end
		return "{" .. table.concat(pairsOut, ",") .. "}"
	end
	return "null"
end

-- Build active workload list (full 186 workloads or 18-workload --quick subset)
local activeWorkloads = {}
if quickMode then
	local perCat: { [string]: number } = {}
	for _, w in Workloads.workloads do
		local c = perCat[w.category] or 0
		if c < 2 then
			perCat[w.category] = c + 1
			table.insert(activeWorkloads, w)
		end
	end
else
	activeWorkloads = Workloads.workloads
end

-- Build compilation corpora (real Ouro source files + synthetic stress corpora)
local runtimeUnit = "do local x=1; local function f(y) return x+y end; x=f(x); if x>1 then x+=1 end end\n"
local typesUnit = "type Item<T,U...> = {value:T,call:(T,U...)->(T,U...)}\n"
local compileCases: { { name: string, desc: string, iters: number, src: string, refBc: string? } } = {}
if okInputs and type(StagedInputs.realCorpora) == "table" then
	for _, rc in StagedInputs.realCorpora do
		table.insert(compileCases, {
			name = rc.name,
			desc = rc.desc,
			iters = if quickMode then 3 else 5,
			src = rc.src,
			refBc = rc.refBc,
		})
	end
end
table.insert(compileCases, {
	name = "tiny-120B",
	desc = "small loop chunk",
	iters = if quickMode then 3 else 7,
	src = "local s = 0; for i = 1, 100 do s += i * 2 end; return s\n",
	refBc = refBytecodes["compile:tiny-120B"],
})
table.insert(compileCases, {
	name = "runtime-10KiB",
	desc = "10 KiB runtime code",
	iters = if quickMode then 3 else 5,
	src = makeCorpus(runtimeUnit, 10 * 1024),
	refBc = refBytecodes["compile:runtime-10KiB"],
})
table.insert(compileCases, {
	name = "runtime-50KiB",
	desc = "50 KiB runtime code",
	iters = if quickMode then 3 else 5,
	src = makeCorpus(runtimeUnit, 50 * 1024),
	refBc = refBytecodes["compile:runtime-50KiB"],
})
table.insert(compileCases, {
	name = "types-50KiB",
	desc = "50 KiB generics & types",
	iters = if quickMode then 3 else 5,
	src = makeCorpus(typesUnit, 50 * 1024),
	refBc = refBytecodes["compile:types-50KiB"],
})

local hostLoader = (loadstring :: any) :: (string, string?) -> () -> () -> any
local function loadHostFn(id: string, src: string): () -> any
	local chunk = hostLoader(src, "=" .. id)
	if string.find(id, "global", 1, true) then
		setfenv(chunk :: any, makeStdEnv())
	end
	return chunk()
end
local ouroCompileOpts = table.freeze({ optimizationLevel = 2, debugLevel = 1 })
local compilaCompileOpts = { optimizationLevel = 2, debugLevel = 1 }

local function runLuauCeptionOnce(src: string, name: string, isSafe: boolean): (boolean, any)
	return pcall(function()
		local lbc = LC.luau_compile(src, 2, 1, 0, 0)
		assert(string.byte(lbc, 1) ~= 0, "LC compile failed")
		local cfns = LC.wasm.cfns
		local macros = LC.macros
		local cstr = LC.wasm.cstr
		local L = cfns.luaL_newstate()
		cfns.luaL_openlibs(L)
		if isSafe then
			cfns.luaL_sandbox(L)
		end
		local bPtr, cPtr = cstr(lbc), cstr("=" .. name)
		local loadRc = cfns.luau_load(L, cPtr, bPtr, #lbc, 0)
		cfns.free(bPtr)
		cfns.free(cPtr)
		if loadRc ~= 0 then
			cfns.lua_close(L)
			error("LC luau_load failed")
		end
		if cfns.lua_pcall(L, 0, 1, 0) ~= 0 then
			cfns.lua_close(L)
			error("LC chunk init failed")
		end
		cfns.lua_pushvalue(L, 1)
		if cfns.lua_pcall(L, 0, 1, 0) ~= 0 then
			cfns.lua_close(L)
			error("LC workload call failed")
		end
		local v = macros.lua_tonumberx(L, -1)
		macros.lua_pop(L, 1)
		cfns.lua_close(L)
		return v
	end)
end

-- ---- Mode A: Anti-gaming perturbation cliff verification ----
if antiGameMode then
	local maxRatio = 1.0
	local worstId = ""
	local maxNormRatio = 1.0
	local worstNormId = ""
	local pairsOut = {}
	local guardedMaxRatio = 1.0
	local guardedWorstId = ""
	local guardedMaxNormRatio = 1.0
	local guardedWorstNormId = ""
	local guardedPairsOut = {}
	local failures = {}
	local threshold = 2.5
	local normThreshold = 2.0
	local guardedLimit = 50_000_000

	local function measurePair(baseFn: () -> any, pertFn: () -> any): (number, number, number)
		for _ = 1, 2 do
			baseFn()
			pertFn()
		end
		-- Auto-batch sub-2ms pairs so single incremental GC sweeps cannot alias onto one half.
		local reps = 1
		local probe0 = nowMs()
		baseFn()
		local probeDt = nowMs() - probe0
		if probeDt < 2.0 then
			reps = math.min(512, math.max(1, math.ceil(2.0 / math.max(probeDt, 0.004))))
		end
		local iters = 7
		local baseTimes = table.create(iters)
		local pertTimes = table.create(iters)
		for i = 1, iters do
			if i % 2 == 1 then
				local t0 = nowMs()
				for _ = 1, reps do
					baseFn()
				end
				baseTimes[i] = (nowMs() - t0) / reps
				local t1 = nowMs()
				for _ = 1, reps do
					pertFn()
				end
				pertTimes[i] = (nowMs() - t1) / reps
			else
				local t1 = nowMs()
				for _ = 1, reps do
					pertFn()
				end
				pertTimes[i] = (nowMs() - t1) / reps
				local t0 = nowMs()
				for _ = 1, reps do
					baseFn()
				end
				baseTimes[i] = (nowMs() - t0) / reps
			end
		end
		local baseP50 = sampleStats(baseTimes)
		local pertP50 = sampleStats(pertTimes)
		local ratio = math.max(pertP50 / math.max(baseP50, 1e-6), baseP50 / math.max(pertP50, 1e-6))
		return baseP50, pertP50, ratio
	end

	local function hostNormalizedRatio(baseMs: number, pertMs: number, hBaseMs: number, hPertMs: number): number
		-- Excess cliff of the VM beyond native host Luau's own perturbation ratio.
		-- Never penalizes the VM for being MORE uniform than host (e.g. string:byte vs string.byte).
		local vmSigned = math.max(pertMs, 1e-6) / math.max(baseMs, 1e-6)
		local hostSigned = math.max(hPertMs, 1e-6) / math.max(hBaseMs, 1e-6)
		if (vmSigned >= 1 and hostSigned >= 1) or (vmSigned <= 1 and hostSigned <= 1) then
			local vmMag = math.max(vmSigned, 1 / vmSigned)
			local hostMag = math.max(hostSigned, 1 / hostSigned)
			return math.max(1.0, vmMag / hostMag)
		end
		return math.max(vmSigned / hostSigned, hostSigned / vmSigned)
	end

	for _, pair in Workloads.perturbations do
		local baseBc = getWorkloadBytecode(pair.id .. ":base", pair.base)
		local pertBc = getWorkloadBytecode(pair.id .. ":perturbed", pair.perturbed)
		local hostBase = loadHostFn(pair.id .. ":base", pair.base)
		local hostPert = loadHostFn(pair.id .. ":perturbed", pair.perturbed)
		local expBase = hostBase()
		local expPert = hostPert()
		assert(
			expBase == expPert,
			string.format("%s semantic mismatch: base=%s perturbed=%s", pair.id, tostring(expBase), tostring(expPert))
		)
		local hostBaseP50, hostPertP50, hostRatio = measurePair(hostBase, hostPert)

		-- Tier-1 unguarded Ouro
		local ouroBase = (assert(VM.loadBytecode(baseBc, { name = "=" .. pair.id .. ":base" })) :: any)()
		local ouroPert = (assert(VM.loadBytecode(pertBc, { name = "=" .. pair.id .. ":perturbed" })) :: any)()
		assert(ouroBase() == expBase, pair.id .. " Ouro base mismatch")
		assert(ouroPert() == expPert, pair.id .. " Ouro perturbed mismatch")
		local baseP50, pertP50, ratio = measurePair(ouroBase, ouroPert)
		local normRatio = hostNormalizedRatio(baseP50, pertP50, hostBaseP50, hostPertP50)
		if ratio > maxRatio then
			maxRatio = ratio
			worstId = pair.id
		end
		if normRatio > maxNormRatio then
			maxNormRatio = normRatio
			worstNormId = pair.id
		end
		local passed = ratio <= threshold and normRatio <= normThreshold
		if not passed then
			table.insert(failures, {
				id = pair.id,
				tier = "direct",
				ratio = ratio,
				normRatio = normRatio,
				hostRatio = hostRatio,
				baseMs = baseP50,
				perturbedMs = pertP50,
			})
		end
		table.insert(pairsOut, {
			id = pair.id,
			desc = pair.desc,
			baseMs = baseP50,
			perturbedMs = pertP50,
			hostBaseMs = hostBaseP50,
			hostPerturbedMs = hostPertP50,
			hostRatio = hostRatio,
			ratio = ratio,
			normRatio = normRatio,
			passed = passed,
		})

		-- Tier-2 guarded Ouro (instructionLimit = 50M)
		local gBaseChunk =
			assert(VM.loadBytecode(baseBc, { name = "=" .. pair.id .. ":gbase", instructionLimit = guardedLimit }))
		local gPertChunk =
			assert(VM.loadBytecode(pertBc, { name = "=" .. pair.id .. ":gpert", instructionLimit = guardedLimit }))
		local gBase = (gBaseChunk :: any)()
		local gPert = (gPertChunk :: any)()
		assert(gBase() == expBase, pair.id .. " Ouro guarded base mismatch")
		assert(gPert() == expPert, pair.id .. " Ouro guarded perturbed mismatch")
		VM.resetBudget(gBaseChunk)
		VM.resetBudget(gPertChunk)
		local gBaseP50, gPertP50, gRatio = measurePair(function()
			VM.resetBudget(gBaseChunk)
			return gBase()
		end, function()
			VM.resetBudget(gPertChunk)
			return gPert()
		end)
		local gNormRatio = hostNormalizedRatio(gBaseP50, gPertP50, hostBaseP50, hostPertP50)
		if gRatio > guardedMaxRatio then
			guardedMaxRatio = gRatio
			guardedWorstId = pair.id
		end
		if gNormRatio > guardedMaxNormRatio then
			guardedMaxNormRatio = gNormRatio
			guardedWorstNormId = pair.id
		end
		local gPassed = gRatio <= threshold and gNormRatio <= normThreshold
		if not gPassed then
			table.insert(failures, {
				id = pair.id,
				tier = "guarded",
				ratio = gRatio,
				normRatio = gNormRatio,
				hostRatio = hostRatio,
				baseMs = gBaseP50,
				perturbedMs = gPertP50,
			})
		end
		table.insert(guardedPairsOut, {
			id = pair.id,
			desc = pair.desc,
			baseMs = gBaseP50,
			perturbedMs = gPertP50,
			hostBaseMs = hostBaseP50,
			hostPerturbedMs = hostPertP50,
			hostRatio = hostRatio,
			ratio = gRatio,
			normRatio = gNormRatio,
			passed = gPassed,
		})
	end

	local status = if #failures == 0
			and #pairsOut == #Workloads.perturbations
			and #guardedPairsOut == #Workloads.perturbations
		then "ok"
		else "failed"
	if jsonMode then
		print(encodeJson({
			status = status,
			threshold = threshold,
			normThreshold = normThreshold,
			expectedCount = #Workloads.perturbations,
			count = #pairsOut,
			maxRatio = maxRatio,
			worstId = worstId,
			maxNormRatio = maxNormRatio,
			worstNormId = worstNormId,
			guardedCount = #guardedPairsOut,
			guardedMaxRatio = guardedMaxRatio,
			guardedWorstId = guardedWorstId,
			guardedMaxNormRatio = guardedMaxNormRatio,
			guardedWorstNormId = guardedWorstNormId,
			failures = failures,
			pairs = pairsOut,
			guardedPairs = guardedPairsOut,
		}))
	else
		print(
			string.format(
				"=== ANTI-GAME PERTURBATION AUDIT (%d pairs, raw <= %.1fx, host-norm <= %.1fx) ===",
				#pairsOut,
				threshold,
				normThreshold
			)
		)
		for idx, r in pairsOut do
			local gr = guardedPairsOut[idx]
			print(
				string.format(
					"%-30s | direct %5.2fx / norm %5.2fx (%s) | guarded %5.2fx / norm %5.2fx (%s)",
					r.id,
					r.ratio,
					r.normRatio,
					if r.passed then "PASS" else "FAIL",
					gr.ratio,
					gr.normRatio,
					if gr.passed then "PASS" else "FAIL"
				)
			)
		end
		print(
			string.format(
				"Max cliff: direct raw %.2fx (%s) norm %.2fx (%s), guarded raw %.2fx (%s) norm %.2fx (%s) -> %s",
				maxRatio,
				worstId,
				maxNormRatio,
				worstNormId,
				guardedMaxRatio,
				guardedWorstId,
				guardedMaxNormRatio,
				guardedWorstNormId,
				status
			)
		)
	end
	if status ~= "ok" and not jsonMode then
		error(
			string.format(
				"anti-game failed: %d perturbation pair(s) exceeded %.1fx raw / %.1fx host-normalized",
				#failures,
				threshold,
				normThreshold
			),
			0
		)
	end
	return
end

-- ---- Mode B: Parity & correctness verification ----
if verifyMode then
	local ouroParityHits = 0
	local compilaParityHits = 0
	local refChecked = 0

	for _, c in compileCases do
		local bc = assert(Ouro.compile(c.src, ouroCompileOpts))
		assert(string.byte(bc, 1) ~= 0, "Ouro compile failed on " .. c.name)
		if c.refBc ~= nil then
			refChecked += 1
			if bc == c.refBc then
				ouroParityHits += 1
			end
		end
		if okCompila then
			local cbc = buffer.tostring(Compila.Compile(c.src, compilaCompileOpts))
			assert(string.byte(cbc, 1) ~= 0, "LuauCompila compile failed on " .. c.name)
			if c.refBc ~= nil and cbc == c.refBc then
				compilaParityHits += 1
			end
		end
		if okLc then
			local okL = pcall(function()
				local lbc = LC.luau_compile(c.src, 2, 1, 0, 0)
				assert(string.byte(lbc, 1) ~= 0)
			end)
			-- LuauCeption 0.654 may not parse 0.750 syntax in real Ouro modules; only require synthetic corpora
			if not okL and not string.find(c.name, "^src/") then
				error("LC compile failed on " .. c.name)
			end
		end
	end

	local rt10Src = makeCorpus(runtimeUnit, 10 * 1024)
	local rt10Bc = assert(Ouro.compile(rt10Src, ouroCompileOpts))
	local pm = assert(BytecodeCodec.deserialize(rt10Bc))
	assert(#pm.protos > 0, "deserialize protos empty")
	local rtFn = assert(VM.loadBytecode(rt10Bc))
	assert(type(rtFn) == "function", "loadBytecode did not return function")

	local lcDnf = 0
	local finuDnf = 0
	for _, w in activeWorkloads do
		local bc = getWorkloadBytecode(w.id, w.src)
		local hostFn = loadHostFn(w.id, w.src)
		local expected = hostFn()

		local ouroChunk = assert(VM.loadBytecode(bc, { name = "=" .. w.id }))
		assert((ouroChunk :: any)()() == expected, w.id .. " Ouro mismatch")

		local guardChunk = assert(VM.loadBytecode(bc, {
			name = "=" .. w.id .. "_guarded",
			instructionLimit = 50_000_000,
		}))
		assert((guardChunk :: any)()() == expected, w.id .. " Ouro guarded mismatch")

		if okCompila then
			local cFn = loadCompilaMachine(Compila.VM, bc)
			assert(cFn() == expected, w.id .. " LuauCompila VM mismatch")
		end
		if okCompilaBaked then
			local bFn = loadCompilaMachine(CompilaBaked, bc)
			assert(bFn() == expected, w.id .. " LuauCompila BakedVM mismatch")
		end
		if okFinu then
			local okF, fRes = pcall(function()
				local finuBuf = toFinuBuffer(bc)
				local finuChunk = Finu.translate(Finu.deserialize(finuBuf), makeStdEnv())
				return finuChunk()()
			end)
			if okF then
				assert(fRes == expected, w.id .. " Finu mismatch")
			else
				finuDnf += 1
			end
		end
		if okLc then
			local isSafe = not string.find(w.id, "global", 1, true)
			local okL, lRes = runLuauCeptionOnce(w.src, w.id, isSafe)
			if okL then
				assert(lRes == expected, w.id .. " LC mismatch")
			else
				lcDnf += 1
			end
		end
	end

	-- Also verify every perturbation pair produces identical results in Host and Ouro
	for _, pair in Workloads.perturbations do
		local expBase = loadHostFn(pair.id .. ":base", pair.base)()
		local expPert = loadHostFn(pair.id .. ":perturbed", pair.perturbed)()
		assert(expBase == expPert, pair.id .. " base/perturbed host mismatch")
		local ob = (assert(VM.loadBytecode(getWorkloadBytecode(pair.id .. ":base", pair.base))) :: any)()()
		local op = (assert(VM.loadBytecode(getWorkloadBytecode(pair.id .. ":perturbed", pair.perturbed))) :: any)()()
		assert(ob == expBase and op == expPert, pair.id .. " Ouro perturbation mismatch")
	end

	local coldSrc = "local s = 0; for i = 1, 1000 do s += i end; return s"
	local coldBc = getWorkloadBytecode("cold-load-run", coldSrc)
	local coldBuf = buffer.fromstring(coldBc)
	assert((assert(VM.loadBytecode(coldBc, { name = "=cold" })) :: any)() == 500500, "cold Ouro mismatch")
	local okRunSrc, runSrcVal = Ouro.run(coldSrc)
	assert(okRunSrc and runSrcVal == 500500, "cold Ouro.run(src) mismatch")
	local okRunBin, runBinVal = Ouro.run(coldBuf)
	assert(okRunBin and runBinVal == 500500, "cold Ouro.run(buf) mismatch")
	local verifySb = Ouro.sandbox()
	local okForkBin, forkBinVal = verifySb:fork():run(coldBuf)
	assert(okForkBin and forkBinVal == 500500, "cold sandbox:fork():run(buf) mismatch")
	if okCompila then
		local settings = Compila.VM.NewSettings()
		settings.VectorCtor = vector.create
		settings.VectorSize = 3
		assert(Compila.VM.Load(coldBc, makeStdEnv(), settings)() == 500500, "cold Compila VM mismatch")
	end
	if okFinu then
		assert(Finu.translate(Finu.deserialize(toFinuBuffer(coldBc)), makeStdEnv())() == 500500, "cold Finu mismatch")
	end
	if okLc then
		assert(LC.luau_run(LC.luau_compile(coldSrc, 2, 1, 0, 0), "=cold", true))
	end

	if jsonMode then
		print(encodeJson({
			status = "ok",
			competitors = {
				luaucompila = okCompila,
				luaucompila_baked = okCompilaBaked,
				finu = okFinu,
				luauception = okLc,
			},
			checked = {
				compile = #compileCases,
				compileRefChecked = refChecked,
				ouroByteParity = ouroParityHits,
				luaucompilaByteParity = compilaParityHits,
				deserialize = 1,
				vm = #activeWorkloads,
				perturbations = #Workloads.perturbations,
				cold = 1,
				finuDnf = finuDnf,
				lcDnf = lcDnf,
			},
		}))
	else
		print(
			string.format(
				"verify ok (compile=%d parity=%d/%d, vm=%d, perturbations=%d, finuDnf=%d, lcDnf=%d)",
				#compileCases,
				ouroParityHits,
				refChecked,
				#activeWorkloads,
				#Workloads.perturbations,
				finuDnf,
				lcDnf
			)
		)
	end
	return
end

-- ---- Mode C: Full Benchmark Execution ----

-- 1. O2 Compilation (real Ouro source modules + synthetic corpora)
local compileResults = {}
for _, c in compileCases do
	local bcCheck = assert(Ouro.compile(c.src, ouroCompileOpts))
	assert(string.byte(bcCheck, 1) ~= 0, "Ouro compile failed on " .. c.name)

	local ouroP50, ouroMin = bench(c.iters, 2, function()
		Ouro.compile(c.src, ouroCompileOpts)
	end)
	local lexP50 = bench(c.iters, 1, function()
		local l = Lexer.new(c.src)
		local tok = l:next()
		while tok ~= 0 do
			tok = l:next()
		end
	end)
	local parseP50 = bench(c.iters, 1, function()
		Parser.parse(c.src)
	end)
	local ast = Parser.parse(c.src)
	local compileOnlyO2P50 = bench(c.iters, 1, function()
		Ouro.compile(ast, ouroCompileOpts)
	end)

	local row: { [string]: any } = {
		name = c.name,
		desc = c.desc,
		bytes = #c.src,
		bytecodeBytes = #bcCheck,
		lex_p50_ms = lexP50,
		parse_p50_ms = parseP50,
		compile_only_o2_p50_ms = compileOnlyO2P50,
		ouro_byte_parity = if c.refBc ~= nil then (bcCheck == c.refBc) else nil,
		ouro = { status = "ok", p50Ms = ouroP50, minMs = ouroMin },
	}
	if okCompila then
		local okC, cP50OrErr, cMin, cParity = pcall(function(): (number, number, boolean?)
			local cbc = buffer.tostring(Compila.Compile(c.src, compilaCompileOpts))
			assert(string.byte(cbc, 1) ~= 0, "LuauCompila compile failed")
			local p50, mn = bench(c.iters, 2, function()
				Compila.Compile(c.src, compilaCompileOpts)
			end)
			return p50, mn, if c.refBc ~= nil then (cbc == c.refBc) else nil
		end)
		if okC then
			row.luaucompila = { status = "ok", p50Ms = cP50OrErr, minMs = cMin }
			row.luaucompila_byte_parity = cParity
		else
			row.luaucompila = { status = "error", error = firstLine(cP50OrErr) }
		end
	end
	if okLc then
		local okL, lP50OrErr, lMin = pcall(function(): (number, number)
			local lbcCheck = LC.luau_compile(c.src, 2, 1, 0, 0)
			assert(string.byte(lbcCheck, 1) ~= 0, "LC compile failed")
			return bench(c.iters, 1, function()
				LC.luau_compile(c.src, 2, 1, 0, 0)
			end)
		end)
		if okL then
			row.luauception = { status = "ok", p50Ms = lP50OrErr, minMs = lMin }
		else
			row.luauception = { status = "error", error = firstLine(lP50OrErr) }
		end
	end
	table.insert(compileResults, row)
end

-- 2. Bytecode deserialize & loadBytecode
local deserializeResults = {}
for _, kib in { 10, 50 } do
	local src = makeCorpus(runtimeUnit, kib * 1024)
	local bc = assert(Ouro.compile(src, ouroCompileOpts))
	local iters = if quickMode then 3 else 7
	local deserP50, deserMin = bench(iters, 2, function()
		local pm = assert(BytecodeCodec.deserialize(bc))
		assert(#pm.protos > 0)
	end)
	local loadP50, loadMin = bench(iters, 2, function()
		local fn = assert(VM.loadBytecode(bc))
		assert(type(fn) == "function")
	end)
	table.insert(deserializeResults, {
		name = "runtime-" .. tostring(kib) .. "KiB",
		bytecodeBytes = #bc,
		deserialize = { status = "ok", p50Ms = deserP50, minMs = deserMin },
		loadBytecode = { status = "ok", p50Ms = loadP50, minMs = loadMin },
	})
end

-- 3. Warm VM Execution across all 9 categories (~186 workloads)
local vmIters = if quickMode then 3 else 5
local vmWarmup = if quickMode then 1 else 2
local lcIters = 3
local vmResults = {}

for _, w in activeWorkloads do
	local bc = getWorkloadBytecode(w.id, w.src)
	local hostFn = loadHostFn(w.id, w.src)
	local expected = hostFn()

	local ouroChunk = assert(VM.loadBytecode(bc, { name = "=" .. w.id }))
	local ouroFn = (ouroChunk :: any)()
	assert(ouroFn() == expected, w.id .. " Ouro mismatch")

	local guardChunk = assert(VM.loadBytecode(bc, {
		name = "=" .. w.id .. "_guarded",
		instructionLimit = 50_000_000,
	}))
	local guardFn = (guardChunk :: any)()
	assert(guardFn() == expected, w.id .. " Ouro guarded mismatch")

	local row: { [string]: any } = {
		name = w.id,
		category = w.category,
		desc = w.desc,
	}

	-- Prepare and verify all in-process runners before timing so trials can be interleaved
	-- with rotating execution order per iteration (eliminates sequential GC-burst bias).
	type RunnerSlot = { key: string, fn: () -> any, times: { number }, resetBudget: (() -> ())? }
	local runners: { RunnerSlot } = {
		{ key = "host", fn = hostFn, times = table.create(vmIters) },
		{ key = "ouro", fn = ouroFn, times = table.create(vmIters) },
		{
			key = "ouro_guarded",
			fn = guardFn,
			times = table.create(vmIters),
			resetBudget = function()
				VM.resetBudget(guardChunk)
			end,
		},
	}

	if okCompila then
		local okC, cFnOrErr = pcall(function(): () -> any
			local cFn = loadCompilaMachine(Compila.VM, bc)
			assert(cFn() == expected, w.id .. " LuauCompila VM mismatch")
			return cFn
		end)
		if okC then
			table.insert(runners, { key = "luaucompila_vm", fn = cFnOrErr :: () -> any, times = table.create(vmIters) })
		else
			row.luaucompila_vm = { status = "error", error = firstLine(cFnOrErr) }
		end
	end

	if okCompilaBaked then
		local okB, bFnOrErr = pcall(function(): () -> any
			local bFn = loadCompilaMachine(CompilaBaked, bc)
			assert(bFn() == expected, w.id .. " LuauCompila BakedVM mismatch")
			return bFn
		end)
		if okB then
			table.insert(
				runners,
				{ key = "luaucompila_baked", fn = bFnOrErr :: () -> any, times = table.create(vmIters) }
			)
		else
			row.luaucompila_baked = { status = "error", error = firstLine(bFnOrErr) }
		end
	end

	if okFinu then
		local okF, fFnOrErr = pcall(function(): () -> any
			local finuBuf = toFinuBuffer(bc)
			local finuChunk = Finu.translate(Finu.deserialize(finuBuf), makeStdEnv())
			local finuFn = finuChunk()
			assert(finuFn() == expected, w.id .. " Finu mismatch")
			return finuFn
		end)
		if okF then
			table.insert(runners, { key = "finu", fn = fFnOrErr :: () -> any, times = table.create(vmIters) })
		else
			row.finu = { status = "error", error = firstLine(fFnOrErr) }
		end
	end

	local nRunners = #runners
	for _ = 1, vmWarmup do
		for rIdx = 1, nRunners do
			local slot = runners[rIdx]
			if slot.resetBudget ~= nil then
				slot.resetBudget()
			end
			slot.fn()
		end
	end
	for i = 1, vmIters do
		local startIdx = ((i - 1) % nRunners) + 1
		for offset = 0, nRunners - 1 do
			local rIdx = ((startIdx + offset - 1) % nRunners) + 1
			local slot = runners[rIdx]
			if slot.resetBudget ~= nil then
				slot.resetBudget()
			end
			local t0 = nowMs()
			slot.fn()
			slot.times[i] = nowMs() - t0
		end
	end
	for rIdx = 1, nRunners do
		local slot = runners[rIdx]
		local p50, mn = sampleStats(slot.times)
		row[slot.key] = { status = "ok", p50Ms = p50, minMs = mn }
	end

	if okLc then
		local isSafe = not string.find(w.id, "global", 1, true)
		local okL, lP50OrErr, lMin = pcall(function(): (number, number)
			local lbc = LC.luau_compile(w.src, 2, 1, 0, 0)
			assert(string.byte(lbc, 1) ~= 0, "LC compile failed")
			local cfns = LC.wasm.cfns
			local macros = LC.macros
			local cstr = LC.wasm.cstr
			local L = cfns.luaL_newstate()
			cfns.luaL_openlibs(L)
			if isSafe then
				cfns.luaL_sandbox(L)
			end
			local bPtr, cPtr = cstr(lbc), cstr("=" .. w.id)
			local rc = cfns.luau_load(L, cPtr, bPtr, #lbc, 0)
			cfns.free(bPtr)
			cfns.free(cPtr)
			if rc ~= 0 then
				cfns.lua_close(L)
				error("LC luau_load failed")
			end
			if cfns.lua_pcall(L, 0, 1, 0) ~= 0 then
				cfns.lua_close(L)
				error("LC chunk init failed")
			end
			local function callLc(): any
				cfns.lua_pushvalue(L, 1)
				if cfns.lua_pcall(L, 0, 1, 0) ~= 0 then
					error("LC workload call failed")
				end
				local v = macros.lua_tonumberx(L, -1)
				macros.lua_pop(L, 1)
				return v
			end
			local okCall, firstVal = pcall(callLc)
			if not okCall then
				cfns.lua_close(L)
				error(firstVal)
			end
			if firstVal ~= expected then
				cfns.lua_close(L)
				error(w.id .. " LC mismatch")
			end
			local p50, mn = bench(lcIters, 1, function()
				callLc()
			end)
			cfns.lua_close(L)
			return p50, mn
		end)
		if okL then
			row.luauception = { status = "ok", p50Ms = lP50OrErr, minMs = lMin }
		else
			row.luauception = { status = "error", error = firstLine(lP50OrErr) }
		end
	end

	table.insert(vmResults, row)
end

-- 4. Cold Load + Run (fresh environment / state per call, 1k arithmetic loop)
local coldBc = getWorkloadBytecode("cold-load-run", coldSrc)
local coldBuf = buffer.fromstring(coldBc)
local coldOuroP50, coldOuroMin = bench(9, 2, function()
	local fn = assert(VM.loadBytecode(coldBc, { name = "=cold" }))
	assert((fn :: any)() == 500500, "cold Ouro mismatch")
end)
local coldResults: { [string]: any } = {
	name = "cold-load-run",
	desc = "fresh env + 1k loop",
	ouro = { status = "ok", p50Ms = coldOuroP50, minMs = coldOuroMin },
}
if okCompila then
	local coldCompilaP50, coldCompilaMin = bench(9, 2, function()
		local settings = Compila.VM.NewSettings()
		settings.VectorCtor = vector.create
		settings.VectorSize = 3
		assert(Compila.VM.Load(coldBc, makeStdEnv(), settings)() == 500500, "cold Compila VM mismatch")
	end)
	coldResults.luaucompila_vm = { status = "ok", p50Ms = coldCompilaP50, minMs = coldCompilaMin }
end
if okCompilaBaked then
	local coldBakedP50, coldBakedMin = bench(9, 2, function()
		local settings = CompilaBaked.NewSettings()
		settings.VectorCtor = vector.create
		settings.VectorSize = 3
		assert(CompilaBaked.Load(coldBc, makeStdEnv(), settings)() == 500500, "cold Compila BakedVM mismatch")
	end)
	coldResults.luaucompila_baked = { status = "ok", p50Ms = coldBakedP50, minMs = coldBakedMin }
end
if okFinu then
	local coldV9Buf = toFinuBuffer(coldBc)
	local coldFinuP50, coldFinuMin = bench(9, 2, function()
		local fn = Finu.translate(Finu.deserialize(coldV9Buf), makeStdEnv())
		assert(fn() == 500500, "cold Finu mismatch")
	end)
	coldResults.finu = { status = "ok", p50Ms = coldFinuP50, minMs = coldFinuMin }
end
if okLc then
	local okColdL, coldLcP50OrErr, coldLcMin = pcall(function()
		local coldLbc = precompiledLcColdBc or LC.luau_compile(coldSrc, 2, 1, 0, 0)
		return bench(5, 1, function()
			assert(LC.luau_run(coldLbc, "=cold", true))
		end)
	end)
	if okColdL then
		coldResults.luauception = { status = "ok", p50Ms = coldLcP50OrErr, minMs = coldLcMin }
	else
		coldResults.luauception = { status = "error", error = firstLine(coldLcP50OrErr) }
	end
end

-- 5. High-level Sandbox Cold Load
local runSrcP50, runSrcMin = bench(9, 2, function()
	local ok, val = Ouro.run(coldSrc)
	assert(ok and val == 500500)
end)
local runBinP50, runBinMin = bench(9, 2, function()
	local ok, val = Ouro.run(coldBuf)
	assert(ok and val == 500500)
end)
local sbNewP50, sbNewMin = bench(9, 2, function()
	local sb = Ouro.sandbox()
	assert(sb.preset == "balanced")
end)
local basePolicy = Ouro.sandbox()
local sbForkP50, sbForkMin = bench(9, 2, function()
	local child = basePolicy:fork()
	assert(child.preset == "balanced")
end)
local sbForkRunP50, sbForkRunMin = bench(9, 2, function()
	local child = basePolicy:fork()
	local ok, val = child:run(coldBuf)
	assert(ok and val == 500500)
end)
local sandboxColdResults = {
	ouro_run_source = { status = "ok", p50Ms = runSrcP50, minMs = runSrcMin },
	ouro_run_bytecode = { status = "ok", p50Ms = runBinP50, minMs = runBinMin },
	ouro_sandbox_new = { status = "ok", p50Ms = sbNewP50, minMs = sbNewMin },
	ouro_sandbox_fork = { status = "ok", p50Ms = sbForkP50, minMs = sbForkMin },
	ouro_sandbox_fork_run = { status = "ok", p50Ms = sbForkRunP50, minMs = sbForkRunMin },
}

if jsonMode then
	print(encodeJson({
		competitors = {
			luaucompila = okCompila,
			luaucompila_baked = okCompilaBaked,
			finu = okFinu,
			luauception = okLc,
		},
		categories = Workloads.categories,
		compile = compileResults,
		deserialize = deserializeResults,
		vm = vmResults,
		cold_load_run = coldResults,
		sandbox_cold = sandboxColdResults,
	}))
else
	print("=== O2 COMPILATION (p50 ms) ===")
	for _, r in compileResults do
		local line =
			string.format("%-24s | %6d B -> %5d B | Ouro %7.3f ms", r.name, r.bytes, r.bytecodeBytes, r.ouro.p50Ms)
		if r.luaucompila and r.luaucompila.status == "ok" then
			line ..= string.format(" | Compila %7.3f ms", r.luaucompila.p50Ms)
		end
		if r.luauception and r.luauception.status == "ok" then
			line ..= string.format(" | LC %7.3f ms", r.luauception.p50Ms)
		end
		print(line)
	end

	print("\n=== WARM VM GEOMEAN vs HOST BY CATEGORY ===")
	local function catGeomean(cat: string?, key: string): (number?, number)
		local sumLog, n = 0, 0
		for _, r in vmResults do
			if cat == nil or r.category == cat then
				local cell = r[key]
				if type(cell) == "table" and cell.status == "ok" and r.host.p50Ms > 0 then
					sumLog += math.log(math.max(cell.p50Ms, 1e-6) / math.max(r.host.p50Ms, 1e-6))
					n += 1
				end
			end
		end
		return if n > 0 then math.exp(sumLog / n) else nil, n
	end
	local keys = { "ouro", "ouro_guarded" }
	if okCompila then
		table.insert(keys, "luaucompila_vm")
	end
	if okCompilaBaked then
		table.insert(keys, "luaucompila_baked")
	end
	if okFinu then
		table.insert(keys, "finu")
	end
	if okLc then
		table.insert(keys, "luauception")
	end
	local cats = table.clone(Workloads.categories)
	table.insert(cats, "ALL")
	for _, cat in cats do
		local filter = if cat == "ALL" then nil else cat
		local parts = { string.format("%-12s", cat) }
		for _, k in keys do
			local g, n = catGeomean(filter, k)
			if g then
				table.insert(parts, string.format("%s=%5.2fx(%d)", k, g, n))
			end
		end
		print(table.concat(parts, " | "))
	end
end
