--!strict
--!native
--!optimize 2
-- Tier-1 direct host-frame register VM for clean, unbounded, unhooked modules.
-- Executes verified Luau bytecode directly on Luau host call frames with pooled register
-- files, arity-specialized closure factories, decode-time import/fastcall binding, general
-- host loop drivers, and general straight-line basic-block pair/terminator fusion.
-- Automatically falls back to Tier-2 Threaded VM if policyEpoch changes at runtime.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local BytecodeCodec = require("../../Internal/BytecodeCodec")
local BytecodeDefs = require("../../Internal/BytecodeDefs")
local DirectBlocks = require("./DirectBlocks")
local RuntimeEnv = require("./RuntimeEnv")
local Types = require("../../Types")
local Verifier = require("./Verifier")

type Proto = Types.Proto
type Upval = RuntimeEnv.Upval
type PredecodedProto = RuntimeEnv.PredecodedProto
type ModuleContext = RuntimeEnv.ModuleContext
type ClosureMeta = RuntimeEnv.ClosureMeta
type Registers = DirectBlocks.Registers
type Handler = DirectBlocks.Handler
type Linker = DirectBlocks.Linker
type DecodedInsn = DirectBlocks.DecodedInsn

local OP = BytecodeDefs.Opcodes
local Captures = BytecodeDefs.Captures
local Builtins = BytecodeDefs.Builtins

local LOP_NOP = OP.LOP_NOP
local LOP_BREAK = OP.LOP_BREAK
local LOP_LOADNIL = OP.LOP_LOADNIL
local LOP_LOADB = OP.LOP_LOADB
local LOP_LOADN = OP.LOP_LOADN
local LOP_LOADK = OP.LOP_LOADK
local LOP_MOVE = OP.LOP_MOVE
local LOP_GETGLOBAL = OP.LOP_GETGLOBAL
local LOP_SETGLOBAL = OP.LOP_SETGLOBAL
local LOP_GETUPVAL = OP.LOP_GETUPVAL
local LOP_SETUPVAL = OP.LOP_SETUPVAL
local LOP_CLOSEUPVALS = OP.LOP_CLOSEUPVALS
local LOP_GETIMPORT = OP.LOP_GETIMPORT
local LOP_GETTABLE = OP.LOP_GETTABLE
local LOP_SETTABLE = OP.LOP_SETTABLE
local LOP_GETTABLEKS = OP.LOP_GETTABLEKS
local LOP_SETTABLEKS = OP.LOP_SETTABLEKS
local LOP_GETTABLEN = OP.LOP_GETTABLEN
local LOP_SETTABLEN = OP.LOP_SETTABLEN
local LOP_NEWCLOSURE = OP.LOP_NEWCLOSURE
local LOP_NAMECALL = OP.LOP_NAMECALL
local LOP_CALL = OP.LOP_CALL
local LOP_RETURN = OP.LOP_RETURN
local LOP_JUMP = OP.LOP_JUMP
local LOP_JUMPBACK = OP.LOP_JUMPBACK
local LOP_JUMPIF = OP.LOP_JUMPIF
local LOP_JUMPIFNOT = OP.LOP_JUMPIFNOT
local LOP_JUMPIFEQ = OP.LOP_JUMPIFEQ
local LOP_JUMPIFLE = OP.LOP_JUMPIFLE
local LOP_JUMPIFLT = OP.LOP_JUMPIFLT
local LOP_JUMPIFNOTEQ = OP.LOP_JUMPIFNOTEQ
local LOP_JUMPIFNOTLE = OP.LOP_JUMPIFNOTLE
local LOP_JUMPIFNOTLT = OP.LOP_JUMPIFNOTLT
local LOP_ADD = OP.LOP_ADD
local LOP_SUB = OP.LOP_SUB
local LOP_MUL = OP.LOP_MUL
local LOP_DIV = OP.LOP_DIV
local LOP_MOD = OP.LOP_MOD
local LOP_POW = OP.LOP_POW
local LOP_ADDK = OP.LOP_ADDK
local LOP_SUBK = OP.LOP_SUBK
local LOP_MULK = OP.LOP_MULK
local LOP_DIVK = OP.LOP_DIVK
local LOP_MODK = OP.LOP_MODK
local LOP_POWK = OP.LOP_POWK
local LOP_AND = OP.LOP_AND
local LOP_OR = OP.LOP_OR
local LOP_ANDK = OP.LOP_ANDK
local LOP_ORK = OP.LOP_ORK
local LOP_CONCAT = OP.LOP_CONCAT
local LOP_NOT = OP.LOP_NOT
local LOP_MINUS = OP.LOP_MINUS
local LOP_LENGTH = OP.LOP_LENGTH
local LOP_NEWTABLE = OP.LOP_NEWTABLE
local LOP_DUPTABLE = OP.LOP_DUPTABLE
local LOP_SETLIST = OP.LOP_SETLIST
local LOP_FORNPREP = OP.LOP_FORNPREP
local LOP_FORNLOOP = OP.LOP_FORNLOOP
local LOP_FORGLOOP = OP.LOP_FORGLOOP
local LOP_FORGPREP_INEXT = OP.LOP_FORGPREP_INEXT
local LOP_FASTCALL3 = OP.LOP_FASTCALL3
local LOP_FORGPREP_NEXT = OP.LOP_FORGPREP_NEXT
local LOP_GETVARARGS = OP.LOP_GETVARARGS
local LOP_DUPCLOSURE = OP.LOP_DUPCLOSURE
local LOP_PREPVARARGS = OP.LOP_PREPVARARGS
local LOP_LOADKX = OP.LOP_LOADKX
local LOP_JUMPX = OP.LOP_JUMPX
local LOP_FASTCALL = OP.LOP_FASTCALL
local LOP_COVERAGE = OP.LOP_COVERAGE
local LOP_CAPTURE = OP.LOP_CAPTURE
local LOP_SUBRK = OP.LOP_SUBRK
local LOP_DIVRK = OP.LOP_DIVRK
local LOP_FASTCALL1 = OP.LOP_FASTCALL1
local LOP_FASTCALL2 = OP.LOP_FASTCALL2
local LOP_FASTCALL2K = OP.LOP_FASTCALL2K
local LOP_FORGPREP = OP.LOP_FORGPREP
local LOP_JUMPXEQKNIL = OP.LOP_JUMPXEQKNIL
local LOP_JUMPXEQKB = OP.LOP_JUMPXEQKB
local LOP_JUMPXEQKN = OP.LOP_JUMPXEQKN
local LOP_JUMPXEQKS = OP.LOP_JUMPXEQKS
local LOP_IDIV = OP.LOP_IDIV
local LOP_IDIVK = OP.LOP_IDIVK
local LOP_CALLFB = OP.LOP_CALLFB
local LOP_CMPPROTO = OP.LOP_CMPPROTO
local LOP_FASTPCALL = OP.LOP_FASTPCALL

local LCT_VAL = Captures.LCT_VAL
local LCT_REF = Captures.LCT_REF

local closureMeta = RuntimeEnv.closureMeta
local getClosureMeta = RuntimeEnv.getClosureMeta
local cleanVmEnvs = RuntimeEnv.cleanVmEnvs
local envContexts = RuntimeEnv.envContexts
local ROOT_BITS = RuntimeEnv.ROOT_BITS
local SAFE_INVALIDATION_KEYS = RuntimeEnv.SAFE_INVALIDATION_KEYS
local HOST_WRAPPERS = RuntimeEnv.HOST_WRAPPERS
local hostError = RuntimeEnv.hostError
local hostNext = RuntimeEnv.hostNext
local hostXpcall = RuntimeEnv.hostXpcall
local getLineForPc = RuntimeEnv.getLineForPc
local tryFusePair = DirectBlocks.tryFusePair

local ROOT_BIT_TO_NAME: { [number]: string } = {}
for rootName, rootBit in ROOT_BITS do
	ROOT_BIT_TO_NAME[rootBit] = rootName
end
table.freeze(ROOT_BIT_TO_NAME)

local EMPTY_UPVALS: { any } = table.freeze({}) :: any
local EMPTY_VARARGS: { any } = table.freeze({}) :: any
local LATCH_RET: any = false
local function LATCH_HANDLER(_stack: Registers): Handler?
	return LATCH_RET
end

-- Register file layout:
--   stack[1] = upvals (overwritten with return value 1 on RETURN)
--   stack[2] = varargs table (or nil)
--   stack[3] = nvarargs (overwritten with nrets on general RETURN)
--   stack[4] = openUpvals map { [regSlot]: Upval }? (lazy, closed on CLOSEUPVALS / normal RETURN)
--   stack[5] = multret top (register index + 1) OR free-list next pointer while pooled
--   stack[6] = loopExit handler (only set when breaking out of a host loop)
--   stack[7..] = Luau registers R0..R(maxstacksize - 1)
local REGISTER_BASE = 6
local REG_OFFSET = REGISTER_BASE + 1 -- 0-based Luau register R0 -> stack[7]
local CHAIN_LIMIT = 40
local FREE_POOL_CAP = 32

-- Chunk prefixes registered for error stripping (precomputed with trailing colon).
type DirectPrefixEntry = { pfxColon: string, pfxLen: number }
local directChunkPrefixes: { DirectPrefixEntry } = {}
do
	local _, sample = pcall(function()
		error("@", 1)
	end)
	local pfx = string.match(tostring(sample), "^(.*):%d+: @$") or ""
	if pfx ~= "" then
		table.insert(directChunkPrefixes, { pfxColon = pfx .. ":", pfxLen = #pfx + 1 })
		RuntimeEnv.registerVmChunkPrefix(pfx)
	end
end

-- Weak metadata for zero-allocation error line formatting.
local handlerProto: { [any]: Proto } = setmetatable({}, { __mode = "k" }) :: any
local handlerPc: { [any]: number } = setmetatable({}, { __mode = "k" }) :: any
local ERR_META = {
	shortSrc = (setmetatable({}, { __mode = "k" }) :: any) :: { [Proto]: string },
	linePrefix = (setmetatable({}, { __mode = "k" }) :: any) :: { [Proto]: { [number]: string } },
}
local directEntryDepth = 0
local globalPolicyEpoch = 1
local directLiveEpoch = 0
local extractMode = false
local extractedMeta: ClosureMeta? = nil
local hostDebugInfo: ((...any) -> ...any)? = if debug ~= nil then (debug :: any).info else nil
local DIRECT_SOURCE: string = if hostDebugInfo ~= nil then (hostDebugInfo :: any)(function() end, "s") or "" else ""

local function extractDirectMeta(fn: (...any) -> ...any): ClosureMeta?
	if extractMode or hostDebugInfo == nil then
		return nil
	end
	local src, name = (hostDebugInfo :: (...any) -> ...any)(fn, "sn")
	if src ~= DIRECT_SOURCE or name ~= "__ouroDirectClosure" then
		return nil
	end
	extractMode = true
	extractedMeta = nil
	local prevLiveEpoch = directLiveEpoch
	directLiveEpoch = 0
	local _okExtract = pcall(fn)
	directLiveEpoch = prevLiveEpoch
	local m = extractedMeta
	extractedMeta = nil
	extractMode = false
	if m ~= nil then
		m.closure = fn
	end
	return m
end
RuntimeEnv.registerDirectMetaExtractor(extractDirectMeta)
local hostCoroutine: { [string]: any }? = coroutine :: any
local hostTable: { [string]: any } = table :: any
local hostRawget: (any, any) -> any = rawget :: any
local hostRawequal: (any, any) -> boolean = rawequal :: any
local hostRawlen: (any) -> number = rawlen :: any
local hostPairs: (any) -> ...any = pairs :: any
local hostPairsNext: any = (pairs :: any)({})
local hostGetmetatable: (any) -> any = getmetatable :: any
local hostUnpack: (...any) -> ...any = (table.unpack or unpack) :: any
local typeofFn: (any) -> string = (typeof or type) :: any
local vecLib: any = if vector then vector else nil

local BUF_READ_FNS: { [number]: { fn: (buffer, number) -> number, w: number } } = {}
local BUF_WRITE_FNS: { [number]: { fn: (buffer, number, number) -> (), w: number } } = {}
if buffer ~= nil then
	local bufLib: any = buffer
	BUF_READ_FNS[Builtins.LBF_BUFFER_READI8] = { fn = bufLib.readi8, w = 1 }
	BUF_READ_FNS[Builtins.LBF_BUFFER_READU8] = { fn = bufLib.readu8, w = 1 }
	BUF_READ_FNS[Builtins.LBF_BUFFER_READI16] = { fn = bufLib.readi16, w = 2 }
	BUF_READ_FNS[Builtins.LBF_BUFFER_READU16] = { fn = bufLib.readu16, w = 2 }
	BUF_READ_FNS[Builtins.LBF_BUFFER_READI32] = { fn = bufLib.readi32, w = 4 }
	BUF_READ_FNS[Builtins.LBF_BUFFER_READU32] = { fn = bufLib.readu32, w = 4 }
	BUF_READ_FNS[Builtins.LBF_BUFFER_READF32] = { fn = bufLib.readf32, w = 4 }
	BUF_READ_FNS[Builtins.LBF_BUFFER_READF64] = { fn = bufLib.readf64, w = 8 }
	BUF_WRITE_FNS[Builtins.LBF_BUFFER_WRITEU8] = { fn = bufLib.writeu8, w = 1 }
	BUF_WRITE_FNS[Builtins.LBF_BUFFER_WRITEU16] = { fn = bufLib.writeu16, w = 2 }
	BUF_WRITE_FNS[Builtins.LBF_BUFFER_WRITEU32] = { fn = bufLib.writeu32, w = 4 }
	BUF_WRITE_FNS[Builtins.LBF_BUFFER_WRITEF32] = { fn = bufLib.writef32, w = 4 }
	BUF_WRITE_FNS[Builtins.LBF_BUFFER_WRITEF64] = { fn = bufLib.writef64, w = 8 }
end

local VEC_UNARY_FNS: { [number]: (any) -> any } = {}
local VEC_BINARY_FNS: { [number]: (any, any) -> any } = {}
if vecLib ~= nil then
	VEC_UNARY_FNS[Builtins.LBF_VECTOR_MAGNITUDE] = vecLib.magnitude
	VEC_UNARY_FNS[Builtins.LBF_VECTOR_NORMALIZE] = vecLib.normalize
	VEC_UNARY_FNS[Builtins.LBF_VECTOR_FLOOR] = vecLib.floor
	VEC_UNARY_FNS[Builtins.LBF_VECTOR_CEIL] = vecLib.ceil
	VEC_UNARY_FNS[Builtins.LBF_VECTOR_ABS] = vecLib.abs
	VEC_UNARY_FNS[Builtins.LBF_VECTOR_SIGN] = vecLib.sign
	VEC_BINARY_FNS[Builtins.LBF_VECTOR_DOT] = vecLib.dot
	VEC_BINARY_FNS[Builtins.LBF_VECTOR_CROSS] = vecLib.cross
	VEC_BINARY_FNS[Builtins.LBF_VECTOR_MIN] = vecLib.min
	VEC_BINARY_FNS[Builtins.LBF_VECTOR_MAX] = vecLib.max
end

local TWO_WORD_OP = buffer.create(256)
do
	for _, op in
		{
			LOP_GETGLOBAL,
			LOP_SETGLOBAL,
			LOP_GETIMPORT,
			LOP_GETTABLEKS,
			LOP_SETTABLEKS,
			LOP_NAMECALL,
			LOP_JUMPIFEQ,
			LOP_JUMPIFLE,
			LOP_JUMPIFLT,
			LOP_JUMPIFNOTEQ,
			LOP_JUMPIFNOTLE,
			LOP_JUMPIFNOTLT,
			LOP_NEWTABLE,
			LOP_SETLIST,
			LOP_FORGLOOP,
			LOP_LOADKX,
			LOP_FASTCALL2,
			LOP_FASTCALL2K,
			LOP_FASTCALL3,
			LOP_JUMPXEQKNIL,
			LOP_JUMPXEQKB,
			LOP_JUMPXEQKN,
			LOP_JUMPXEQKS,
			LOP_CALLFB,
			LOP_CMPPROTO,
		}
	do
		buffer.writeu8(TWO_WORD_OP, op, 1)
	end
end

local function isHostTaintType(val: any): boolean
	local t = type(val)
	if t == "userdata" then
		return true
	end
	if (t == "function" or t == "table") and HOST_WRAPPERS[val] ~= nil then
		return true
	end
	return false
end

local function findNearestDirectMeta(targetCo: thread?, startLevel: number): (Proto?, number)
	if hostDebugInfo == nil then
		return nil, 0
	end
	local dbgInfo = hostDebugInfo :: (...any) -> ...any
	for lvl = startLevel, startLevel + 256 do
		local fn: any
		if targetCo ~= nil then
			fn = dbgInfo(targetCo, lvl, "f")
		else
			fn = dbgInfo(lvl, "f")
		end
		if fn == nil then
			break
		end
		local p = handlerProto[fn]
		if p ~= nil then
			return p, handlerPc[fn] or 1
		end
	end
	return nil, 0
end

local NON_THROWING_OPS: { [number]: boolean } = {
	[LOP_NOP] = true,
	[LOP_LOADNIL] = true,
	[LOP_LOADB] = true,
	[LOP_LOADN] = true,
	[LOP_LOADK] = true,
	[LOP_LOADKX] = true,
	[LOP_MOVE] = true,
	[LOP_GETUPVAL] = true,
	[LOP_SETUPVAL] = true,
	[LOP_CLOSEUPVALS] = true,
	[LOP_JUMP] = true,
	[LOP_JUMPBACK] = true,
	[LOP_JUMPX] = true,
	[LOP_JUMPIF] = true,
	[LOP_JUMPIFNOT] = true,
	[LOP_JUMPXEQKNIL] = true,
	[LOP_JUMPXEQKB] = true,
	[LOP_JUMPXEQKN] = true,
	[LOP_JUMPXEQKS] = true,
	[LOP_RETURN] = true,
	[LOP_AND] = true,
	[LOP_OR] = true,
	[LOP_ANDK] = true,
	[LOP_ORK] = true,
	[LOP_NOT] = true,
	[LOP_NEWTABLE] = true,
	[LOP_DUPTABLE] = true,
	[LOP_NEWCLOSURE] = true,
	[LOP_DUPCLOSURE] = true,
	[LOP_CAPTURE] = true,
}

local function stripDirectPrefix(errStr: string): (string, boolean)
	-- Check known VM / Direct chunk prefixes (e.g. Direct.luau, DirectBlocks.luau).
	for _, entry in directChunkPrefixes do
		local pLen = entry.pfxLen
		if string.sub(errStr, 1, pLen) == entry.pfxColon then
			local stripped = string.match(errStr, "^%d+: (.*)$", pLen + 1)
			if stripped then
				return stripped, true
			end
		end
	end
	-- Check DirectBlocks chunk prefix too.
	local dbMatch = string.match(errStr, "^.-DirectBlocks%.luau:%d+: (.*)$")
	if dbMatch then
		return dbMatch, true
	end
	local dMatch = string.match(errStr, "^.-Direct%.luau:%d+: (.*)$")
	if dMatch then
		return dMatch, true
	end
	return errStr, false
end

local rawDirectErrorByThread: { [thread]: any } = setmetatable({}, { __mode = "k" }) :: any
local rawDirectErrorMain: any = nil
local lastRawErrThread: thread? = nil
local lastRawErrVal: any = nil
local directErrWasRaw = false
local resumingDirectCoroutineDepth = 0
local pcallYieldedCount = 0
local pcallDepthByThread: { [thread]: number? } = setmetatable({}, { __mode = "k" }) :: any
local varargSlotsByThread: { [thread]: number? } = setmetatable({}, { __mode = "k" }) :: any
local cachedPcallCo: thread? = nil
local cachedPcallDepth = 0
local cachedVarargCo: thread? = nil
local cachedVarargSlots = 0
local dirtyPoolClears: { () -> () } = {}
local dirtyPoolCount = 0
local directBoundaryThread: thread? = nil
RuntimeEnv.setOnPolicyEpochBump(function()
	globalPolicyEpoch += 1
	if directEntryDepth > 0 and not extractMode then
		directLiveEpoch = globalPolicyEpoch
	end
end)
local MAX_ACTIVE_STACK_SLOTS = 1_000_000
local coRunning = coroutine.running

local function getPcallDepth(co: thread): number
	if co == cachedPcallCo then
		return cachedPcallDepth
	end
	if cachedPcallCo ~= nil then
		pcallDepthByThread[cachedPcallCo] = if cachedPcallDepth == 0 then nil else cachedPcallDepth
	end
	cachedPcallCo = co
	local d = pcallDepthByThread[co] or 0
	cachedPcallDepth = d
	return d
end

local function setPcallDepth(co: thread, d: number)
	if co == cachedPcallCo then
		cachedPcallDepth = d
	else
		pcallDepthByThread[co] = if d == 0 then nil else d
	end
end

local function getVarargSlots(co: thread): number
	if co == cachedVarargCo then
		return cachedVarargSlots
	end
	return varargSlotsByThread[co] or 0
end

local function setVarargSlots(co: thread, slots: number)
	if co == cachedVarargCo then
		cachedVarargSlots = slots
	else
		if cachedVarargCo ~= nil then
			varargSlotsByThread[cachedVarargCo] = if cachedVarargSlots == 0 then nil else cachedVarargSlots
		end
		cachedVarargCo = co
		cachedVarargSlots = slots
	end
end

local function getLinePrefix(p: Proto, pc: number): string
	local cache = ERR_META.linePrefix[p]
	if cache ~= nil then
		local lp = cache[pc]
		if lp ~= nil then
			return lp
		end
	else
		cache = {}
		ERR_META.linePrefix[p] = cache
	end
	local line = getLineForPc(p, pc)
	local lp = if line > 0 then string.format("%s:%d: ", ERR_META.shortSrc[p] or "?", line) else ""
	cache[pc] = lp
	return lp
end

local function formatDirectError(err: any, targetCo: thread?): any
	if targetCo == nil and resumingDirectCoroutineDepth == 0 then
		local savedRaw = rawDirectErrorMain
		if savedRaw ~= nil then
			rawDirectErrorMain = nil
			if err == savedRaw then
				directErrWasRaw = true
				return err
			end
		end
	else
		local co = targetCo or coRunning()
		if lastRawErrThread == co then
			local savedRaw = lastRawErrVal
			lastRawErrThread, lastRawErrVal = nil, nil
			if err == savedRaw then
				directErrWasRaw = true
				return err
			end
		end
		local savedRaw = rawDirectErrorByThread[co]
		if savedRaw ~= nil then
			rawDirectErrorByThread[co] = nil
			if err == savedRaw then
				directErrWasRaw = true
				return err
			end
		end
	end
	directErrWasRaw = false
	if type(err) ~= "string" then
		return err
	end
	local errStr: string = err
	if string.find(errStr, "stack overflow", 1, true) ~= nil then
		local p, pc = findNearestDirectMeta(targetCo, if targetCo ~= nil then 0 else 2)
		if p ~= nil then
			local lp = getLinePrefix(p, pc)
			if lp ~= "" then
				return lp .. "stack overflow"
			end
		end
		return "stack overflow"
	end
	local stripped, wasStripped = stripDirectPrefix(errStr)
	local p, pc = findNearestDirectMeta(targetCo, if targetCo ~= nil then 0 else 2)
	if p == nil then
		return if wasStripped then stripped else errStr
	end
	if not wasStripped then
		local s, e = string.find(errStr, "^.-:%d+: ")
		if s ~= nil and string.find(string.sub(errStr, s, e :: number), "://", 1, true) == nil then
			return errStr
		end
	end
	local lp = getLinePrefix(p, pc)
	if lp ~= "" then
		return lp .. stripped
	end
	return stripped
end

local function directErrHandler(err: any): any
	if resumingDirectCoroutineDepth == 0 and rawDirectErrorMain ~= nil then
		local savedRaw = rawDirectErrorMain
		rawDirectErrorMain = nil
		if err == savedRaw then
			directErrWasRaw = true
			return err
		end
	end
	return formatDirectError(err, nil)
end

local getThreaded: () -> any
local MULTRET_BRIDGE: any = DirectBlocks.MULTRET_BRIDGE
local bridgeRef: { any } = DirectBlocks.bridgeRef

local function coerceFornArgs(rawInit: any, rawLim: any, rawStep: any): (number, number, number)
	local init: number? = if type(rawInit) == "number" then rawInit else tonumber(rawInit)
	if init == nil then
		hostError("invalid 'for' initial value (number expected, got " .. typeofFn(rawInit) .. ")", 0)
	end
	local lim: number? = if type(rawLim) == "number" then rawLim else tonumber(rawLim)
	if lim == nil then
		hostError("invalid 'for' limit (number expected, got " .. typeofFn(rawLim) .. ")", 0)
	end
	local step: number? = if type(rawStep) == "number" then rawStep else tonumber(rawStep)
	if step == nil then
		hostError("invalid 'for' step (number expected, got " .. typeofFn(rawStep) .. ")", 0)
	end
	return init :: number, lim :: number, step :: number
end

local function unpackMultretBridge(buf: { any }, off: number, cnt: number): ...any
	local ok, r = pcall(function()
		return table.pack(hostUnpack(buf, off, off + cnt - 1))
	end)
	if not ok then
		hostError("too many results to unpack", 0)
	end
	return hostUnpack(r, 1, r.n)
end

local function finishDirectPcall(
	fn: any,
	co: thread?,
	savedDepth: number,
	savedVarargs: number,
	ok: boolean,
	...: any
): (boolean, ...any)
	if co == nil then
		cachedPcallDepth = savedDepth
		if cachedVarargSlots ~= savedVarargs then
			cachedVarargSlots = savedVarargs
		end
	else
		if co == cachedPcallCo then
			cachedPcallDepth = savedDepth
		else
			pcallDepthByThread[co] = if savedDepth == 0 then nil else savedDepth
		end
		if cachedVarargCo ~= co or cachedVarargSlots ~= savedVarargs then
			setVarargSlots(co, savedVarargs)
		end
	end
	if not ok then
		local err = ...
		local tm = if type(fn) == "function" then closureMeta[fn] else nil
		if tm ~= nil and (tm.ctx.hasLimits or tm.ctx.hasWriteLimits) then
			local abortErr = RuntimeEnv.getBudgetAbortErr(tm.ctx)
			if abortErr ~= nil then
				hostError(abortErr, 0)
			end
		end
		if type(err) == "string" then
			local s, stripped = RuntimeEnv.stripVmChunkPrefix(err)
			if stripped then
				return false, s
			end
		end
		return false, err
	end
	if (...) == MULTRET_BRIDGE and select("#", ...) == 4 then
		local _, buf, off, cnt = ...
		local newOff = (off :: number) - 1
		(buf :: { any })[newOff] = true
		bridgeRef[1], bridgeRef[2] = buf, newOff
		return MULTRET_BRIDGE, buf, newOff, (cnt :: number) + 1
	end
	return true, ...
end

local function directPcall(fn: any, ...: any): (boolean, ...any)
	if fn == nil and select("#", ...) == 0 then
		hostError("missing argument #1", 0)
	end
	if resumingDirectCoroutineDepth == 0 and cachedPcallCo ~= nil and cachedPcallDepth < 32 then
		local savedDepth = cachedPcallDepth
		local savedVarargs = cachedVarargSlots
		cachedPcallDepth = savedDepth + 1
		return finishDirectPcall(fn, nil, savedDepth, savedVarargs, hostXpcall(fn, directErrHandler, ...))
	end
	local co = coRunning()
	local savedDepth = getPcallDepth(co)
	local savedVarargs = if co == cachedVarargCo then cachedVarargSlots else (varargSlotsByThread[co] or 0)
	if savedDepth >= 32 and type(fn) == "function" then
		local m = getClosureMeta(fn)
		if m ~= nil then
			local threaded = getThreaded()
			RuntimeEnv.bumpPolicyEpoch(m.ctx)
			local ok, count, r1, r2, entryRets = threaded.invokeDirectBridge(m, savedDepth * 2 + 2, ...)
			setPcallDepth(co, savedDepth)
			if not ok then
				setVarargSlots(co, savedVarargs)
				if m.ctx.hasLimits or m.ctx.hasWriteLimits then
					local abortErr = RuntimeEnv.getBudgetAbortErr(m.ctx)
					if abortErr ~= nil then
						hostError(abortErr, 0)
					end
				end
				return false, r1
			end
			if count == 0 then
				return true
			elseif count == 1 then
				return true, r1
			elseif count == 2 then
				return true, r1, r2
			elseif count <= 4000 and entryRets ~= nil then
				return true, hostUnpack(entryRets, 1, count)
			elseif entryRets ~= nil then
				local prefixRoom = savedDepth + 4
				local buf = table.create(prefixRoom + count + 1)
				buf[prefixRoom] = true
				for i = 1, count do
					buf[prefixRoom + i] = entryRets[i]
				end
				bridgeRef[1], bridgeRef[2] = buf, prefixRoom
				return MULTRET_BRIDGE, buf, prefixRoom, count + 1
			end
			return true
		end
	end
	cachedPcallDepth = savedDepth + 1
	return finishDirectPcall(fn, co, savedDepth, savedVarargs, hostXpcall(fn, directErrHandler, ...))
end

local activeXpcallHandler: ((any) -> any)? = nil
local function directXpcallErrAdapter(e: any): any
	local h = activeXpcallHandler :: (any) -> any
	local errRes = h(formatDirectError(e, nil))
	if errRes == MULTRET_BRIDGE then
		return (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
	end
	return errRes
end

local function finishDirectXpcall(
	co: thread,
	savedDepth: number,
	savedVarargs: number,
	prevHandler: ((any) -> any)?,
	ok: boolean,
	...: any
): (boolean, ...any)
	activeXpcallHandler = prevHandler
	if co == cachedPcallCo then
		cachedPcallDepth = savedDepth
	else
		pcallDepthByThread[co] = if savedDepth == 0 then nil else savedDepth
	end
	if cachedVarargCo ~= co or cachedVarargSlots ~= savedVarargs then
		setVarargSlots(co, savedVarargs)
	end
	if ok and (...) == MULTRET_BRIDGE and select("#", ...) == 4 then
		local _, buf, off, cnt = ...
		local newOff = (off :: number) - 1
		(buf :: { any })[newOff] = true
		bridgeRef[1], bridgeRef[2] = buf, newOff
		return MULTRET_BRIDGE, buf, newOff, (cnt :: number) + 1
	end
	return ok, ...
end

local function directXpcall(fn: any, errHandler: any, ...: any): (boolean, ...any)
	if type(errHandler) ~= "function" then
		hostError(
			if errHandler == nil and select("#", ...) == 0
				then "missing argument #2 to 'xpcall' (function expected)"
				else "invalid argument #2 to 'xpcall' (function expected, got " .. typeofFn(errHandler) .. ")",
			0
		)
	end
	local co = coRunning()
	local savedDepth = getPcallDepth(co)
	local savedVarargs = if co == cachedVarargCo then cachedVarargSlots else (varargSlotsByThread[co] or 0)
	-- Check closureMeta directly (never extractDirectMeta) so Direct closures avoid epoch bump + pcall!
	local tm = if fn ~= nil then closureMeta[fn] else nil
	if tm ~= nil and (tm.ctx.hasLimits or tm.ctx.hasWriteLimits) then
		local function checkBudgetAbort(ok: boolean, ...: any): (boolean, ...any)
			setPcallDepth(co, savedDepth)
			setVarargSlots(co, savedVarargs)
			if not ok then
				local abortErr = RuntimeEnv.getBudgetAbortErr(tm.ctx)
				if abortErr ~= nil then
					hostError(abortErr, 0)
				end
			elseif (...) == MULTRET_BRIDGE and select("#", ...) == 4 then
				local _, buf, off, cnt = ...
				local newOff = (off :: number) - 1
				(buf :: { any })[newOff] = true
				bridgeRef[1], bridgeRef[2] = buf, newOff
				return MULTRET_BRIDGE, buf, newOff, (cnt :: number) + 1
			end
			return ok, ...
		end
		return checkBudgetAbort(hostXpcall(fn, function(e: any): any
			if RuntimeEnv.getBudgetAbortErr(tm.ctx) ~= nil then
				return e
			end
			local errRes = errHandler(formatDirectError(e, nil))
			if errRes == MULTRET_BRIDGE then
				return (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
			end
			return errRes
		end, ...))
	end
	if resumingDirectCoroutineDepth == 0 then
		local prevHandler = activeXpcallHandler
		activeXpcallHandler = errHandler
		return finishDirectXpcall(
			co,
			savedDepth,
			savedVarargs,
			prevHandler,
			hostXpcall(fn, directXpcallErrAdapter, ...)
		)
	end
	return finishDirectXpcall(
		co,
		savedDepth,
		savedVarargs,
		activeXpcallHandler,
		hostXpcall(fn, function(e: any): any
			local errRes = errHandler(formatDirectError(e, nil))
			if errRes == MULTRET_BRIDGE then
				return (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
			end
			return errRes
		end, ...)
	)
end

local function directError(msg: any, level: number?): ...any
	if level == 0 then
		if resumingDirectCoroutineDepth == 0 then
			rawDirectErrorMain = msg
		else
			local co = coRunning()
			if lastRawErrThread ~= nil and lastRawErrThread ~= co then
				rawDirectErrorByThread[lastRawErrThread] = lastRawErrVal
			end
			lastRawErrThread, lastRawErrVal = co, msg
		end
		hostError(msg, 0)
	end
	local lvl = 1
	if level ~= nil then
		local n = if type(level) == "number" then level else tonumber(level)
		if not n then
			hostError("invalid argument #2 to 'error' (number expected, got " .. typeofFn(level) .. ")", 0)
		end
		local nv = n :: number
		lvl = if nv >= 0 then math.floor(nv) else math.ceil(nv)
	end
	local out: any = msg
	if (type(msg) == "string" or type(msg) == "number") and lvl > 0 then
		local msgStr = if type(msg) == "string" then msg :: string else tostring(msg)
		-- Walk direct frames to find the requested Lua level, separating recursive calls via __ouroDirectClosure.
		local targetProto: Proto? = nil
		local targetPc = 0
		if hostDebugInfo ~= nil then
			local dbgInfo = hostDebugInfo :: (...any) -> ...any
			if lvl == 1 then
				local f2 = dbgInfo(2, "f")
				if f2 ~= nil then
					local p2 = handlerProto[f2]
					if p2 ~= nil then
						targetProto, targetPc = p2, handlerPc[f2] or 1
					end
				end
			end
			if targetProto == nil then
				local seen = 0
				local countedThisActivation = false
				for sl = 2, 256 do
					local f, fname = dbgInfo(sl, "fn")
					if f == nil then
						break
					end
					if f == hostXpcall then
						local callerFn = dbgInfo(sl + 1, "f")
						if callerFn ~= directPcall and callerFn ~= directXpcall then
							seen += 1
							countedThisActivation = false
							if seen == lvl then
								targetProto = nil
								break
							end
						end
						continue
					end
					if f == directPcall or f == directXpcall then
						seen += 1
						countedThisActivation = false
						if seen == lvl then
							targetProto = nil
							break
						end
						continue
					end
					if fname == "__ouroDirectClosure" then
						countedThisActivation = false
						continue
					end
					local p = handlerProto[f]
					if p ~= nil and not countedThisActivation then
						seen += 1
						countedThisActivation = true
						if seen == lvl then
							targetProto, targetPc = p, handlerPc[f] or 1
							break
						end
					end
				end
			end
		end
		if targetProto ~= nil then
			local lp = getLinePrefix(targetProto, targetPc)
			out = if lp ~= "" then lp .. msgStr else msgStr
		else
			out = msgStr
		end
	end
	if resumingDirectCoroutineDepth == 0 then
		rawDirectErrorMain = out
	else
		local co = coRunning()
		if lastRawErrThread ~= nil and lastRawErrThread ~= co then
			rawDirectErrorByThread[lastRawErrThread] = lastRawErrVal
		end
		lastRawErrThread, lastRawErrVal = co, out
	end
	hostError(out, 0)
end

-- Direct snapshot resolver so VM.traceback(co) and debug.info(co) see clean Tier-1 Direct frames.
local function captureDirectSnapshot(targetThread: thread): { RuntimeEnv.SnapshotFrame }?
	if hostDebugInfo == nil then
		return nil
	end
	local dbgInfo = hostDebugInfo :: (...any) -> ...any
	local frames: { RuntimeEnv.SnapshotFrame } = {}
	local pendingProto: Proto? = nil
	local pendingPc = 0
	for sl = 0, 256 do
		local f, fname = dbgInfo(targetThread, sl, "fn")
		if f == nil then
			break
		end
		local hp = handlerProto[f]
		if hp ~= nil then
			if pendingProto == nil then
				pendingProto, pendingPc = hp, handlerPc[f] or 1
			end
		elseif fname == "__ouroDirectClosure" then
			local cm = getClosureMeta(f)
			if cm ~= nil then
				local pc = if pendingProto == cm.proto then pendingPc else 1
				local line = getLineForPc(cm.proto, pc)
				table.insert(frames, {
					shortSrc = cm.ctx.shortSrc,
					line = if line > 0 then line else (cm.proto.linedefined or 0),
					dname = cm.proto.debugname,
					proto = cm.proto,
					closure = cm.closure,
					isCFrame = false,
					meta = cm,
				})
				pendingProto = nil
			end
		end
	end
	if #frames == 0 and pendingProto ~= nil then
		local pp = pendingProto :: Proto
		local line = getLineForPc(pp, pendingPc)
		table.insert(frames, {
			shortSrc = ERR_META.shortSrc[pp] or "?",
			line = if line > 0 then line else (pp.linedefined or 0),
			dname = pp.debugname,
			proto = pp,
			isCFrame = false,
		})
	end
	local lo, hi = 1, #frames
	while lo < hi do
		frames[lo], frames[hi] = frames[hi], frames[lo]
		lo += 1
		hi -= 1
	end
	return if #frames > 0 then frames else nil
end
RuntimeEnv.registerDirectSnapshot(captureDirectSnapshot)

-- Direct native host coroutine table for Tier-1 Direct VM: wraps yield/close for host-boundary
-- and open-upvalue GC safety while keeping guest-to-guest resumes at native speed.
local openStacksByThread: { [thread]: { [Registers]: boolean }? } = setmetatable({}, { __mode = "k" }) :: any
local closeAllUpvals: (stack: Registers) -> ()

local DirectCallFast: { [string]: any } = {}
local directCoroutine: { [string]: any }? = nil
if hostCoroutine ~= nil then
	local dc: { [string]: any } = {}
	for k, v in hostCoroutine do
		dc[k] = v
	end
	local hostCoCreate: ((...any) -> ...any)? = hostCoroutine.create
	local hostCoResume: ((...any) -> ...any)? = hostCoroutine.resume
	if hostCoCreate ~= nil then
		dc.create = hostCoCreate
	end
	if hostCoResume ~= nil then
		local resumeFn: (...any) -> ...any = hostCoResume
		local function finishResume(
			co: thread,
			prevDepth: number,
			prevThread: thread?,
			prevPcallD: number,
			hadCoPcallD: boolean,
			ok: boolean,
			...: any
		): (boolean, ...any)
			resumingDirectCoroutineDepth -= 1
			directEntryDepth, directBoundaryThread = prevDepth, prevThread
			directLiveEpoch = if prevDepth > 0 then globalPolicyEpoch else 0
			local endPcallD = cachedPcallDepth
			if endPcallD > 0 then
				if not hadCoPcallD then
					pcallYieldedCount += 1
				end
				pcallDepthByThread[co] = endPcallD
			elseif hadCoPcallD then
				pcallDepthByThread[co] = nil
				pcallYieldedCount -= 1
			end
			cachedPcallDepth = prevPcallD
			if not ok then
				local err = ...
				if prevDepth > 0 and not (type(err) == "string" and string.sub(err, 1, 14) == "cannot resume ") then
					return false, formatDirectError(err, co)
				end
				return false, err
			end
			if (...) == MULTRET_BRIDGE and select("#", ...) == 4 then
				local _, buf, off, cnt = ...
				if prevDepth == 0 then
					return true, unpackMultretBridge(buf :: { any }, off :: number, cnt :: number)
				end
				local newOff = (off :: number) - 1
				(buf :: { any })[newOff] = true
				bridgeRef[1], bridgeRef[2] = buf, newOff
				return MULTRET_BRIDGE, buf, newOff, (cnt :: number) + 1
			end
			return true, ...
		end
		dc.resume = function(co: any, ...: any): (boolean, ...any)
			if type(co) ~= "thread" then
				return resumeFn(co, ...)
			end
			local prevDepth, prevThread, prevPcallD = directEntryDepth, directBoundaryThread, cachedPcallDepth
			local coPcallD = if pcallYieldedCount > 0 then pcallDepthByThread[co] else nil
			cachedPcallDepth = coPcallD or 0
			resumingDirectCoroutineDepth += 1
			return finishResume(co, prevDepth, prevThread, prevPcallD, coPcallD ~= nil, resumeFn(co, ...))
		end
	end
	local hostCoWrap: ((...any) -> ...any)? = hostCoroutine.wrap
	if hostCoWrap ~= nil then
		local wrapFn: (...any) -> ...any = hostCoWrap
		local function wrapErrHandler(err: any): any
			if directEntryDepth > 0 and not (type(err) == "string" and string.sub(err, 1, 14) == "cannot resume ") then
				return formatDirectError(err, nil)
			end
			return err
		end
		local function finishWrappedBody(ok: boolean, ...: any): ...any
			if not ok then
				hostError((...), 0)
			end
			if (...) == MULTRET_BRIDGE and select("#", ...) == 4 and directEntryDepth == 0 then
				local _, buf, off, cnt = ...
				return unpackMultretBridge(buf :: { any }, off :: number, cnt :: number)
			end
			return ...
		end
		dc.wrap = function(fn: any): (...any) -> ...any
			if type(fn) ~= "function" then
				return wrapFn(fn)
			end
			return wrapFn(function(...: any): ...any
				return finishWrappedBody(hostXpcall(fn, wrapErrHandler, ...))
			end)
		end
	end
	local hostCoClose: ((thread) -> (boolean, any))? = hostCoroutine.close
	if hostCoClose ~= nil then
		local closeFn: (thread) -> (boolean, any) = hostCoClose
		dc.close = function(co: any): (boolean, any)
			if type(co) == "thread" then
				local st = coroutine.status(co)
				if st ~= "running" and st ~= "normal" then
					if pcallYieldedCount > 0 and pcallDepthByThread[co] ~= nil then
						pcallDepthByThread[co] = nil
						pcallYieldedCount -= 1
					end
					local openSet = openStacksByThread[co]
					if openSet ~= nil then
						openStacksByThread[co] = nil
						for stk in openSet do
							closeAllUpvals(stk)
						end
					end
				end
			end
			return closeFn(co)
		end
	end
	local hostCoYield: ((...any) -> ...any)? = hostCoroutine.yield
	if hostCoYield ~= nil then
		local yieldFn: (...any) -> ...any = hostCoYield
		local function finishYield(prevDepth: number, prevThread: thread?, ...: any): ...any
			directEntryDepth, directBoundaryThread = prevDepth, prevThread
			directLiveEpoch = if prevDepth > 0 then globalPolicyEpoch else 0
			return ...
		end
		dc.yield = function(...: any): ...any
			if
				resumingDirectCoroutineDepth == 0
				and directBoundaryThread ~= nil
				and directBoundaryThread == coRunning()
			then
				local prevDepth, prevThread = directEntryDepth, directBoundaryThread
				directEntryDepth, directBoundaryThread = 0, nil
				directLiveEpoch = 0
				return finishYield(prevDepth, prevThread, yieldFn(...))
			end
			return yieldFn(...)
		end
	end
	table.freeze(dc)
	directCoroutine = dc
end

-- Fixed-arity Direct call builders for statically resolved pcall / xpcall / coroutine.resume / coroutine.yield.
do
	DirectCallFast.isDirectClosure = function(fn: any): boolean
		if closureMeta[fn] ~= nil then
			return true
		end
		if hostDebugInfo ~= nil then
			local src, name = (hostDebugInfo :: (...any) -> ...any)(fn, "sn")
			if src == DIRECT_SOURCE and name == "__ouroDirectClosure" then
				return true
			end
		end
		return false
	end

	local function finishFastPcallErr(
		stack: Registers,
		ra: number,
		ra1: number,
		nrets: number,
		fn: any,
		r1: any,
		afterCont: Handler
	): Handler?
		local tm = if type(fn) == "function" then closureMeta[fn] else nil
		if tm ~= nil and (tm.ctx.hasLimits or tm.ctx.hasWriteLimits) then
			local abortErr = RuntimeEnv.getBudgetAbortErr(tm.ctx)
			if abortErr ~= nil then
				hostError(abortErr, 0)
			end
		end
		if not directErrWasRaw and type(r1) == "string" then
			local s, stripped = RuntimeEnv.stripVmChunkPrefix(r1)
			if stripped then
				r1 = s
			end
		end
		if nrets == 2 then
			stack[ra], stack[ra1] = false, r1
		elseif nrets == 1 then
			stack[ra] = false
		elseif nrets == 3 then
			stack[ra], stack[ra1], stack[ra + 2] = false, r1, nil
		elseif nrets == 4 then
			stack[ra], stack[ra1], stack[ra + 2], stack[ra + 3] = false, r1, nil, nil
		end
		return afterCont(stack)
	end

	DirectCallFast.pcall = function(
		ra: number,
		nargs: number,
		afterCont: Handler,
		fallbackFn: Handler?,
		checkEnv: any,
		expectedPcallRaw: any,
		ctx: ModuleContext?,
		compiledEpoch: number?
	): Handler
		local ra1, ra2, ra3 = ra + 1, ra + 2, ra + 3
		local function storePcall2(stack: Registers, okD: any, r1D: any): Handler?
			if okD ~= MULTRET_BRIDGE then
				stack[ra], stack[ra1] = okD, r1D
			else
				local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
				stack[ra], stack[ra1] = true, bBuf[bOff + 1]
			end
			return afterCont(stack)
		end
		if checkEnv == nil then
			if nargs == 0 then
				return function(stack: Registers): Handler?
					local fn = stack[ra1]
					local savedDepth = cachedPcallDepth
					if savedDepth >= 32 then
						return storePcall2(stack, directPcall(fn))
					end
					local savedVarargs = cachedVarargSlots
					cachedPcallDepth = savedDepth + 1
					local ok, r1 = hostXpcall(fn, directErrHandler)
					cachedPcallDepth = savedDepth
					if ok then
						stack[ra], stack[ra1] =
							true, if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
						return afterCont(stack)
					end
					cachedVarargSlots = savedVarargs
					return finishFastPcallErr(stack, ra, ra1, 2, fn, r1, afterCont)
				end
			elseif nargs == 1 then
				return function(stack: Registers): Handler?
					local fn = stack[ra1]
					local savedDepth = cachedPcallDepth
					if savedDepth >= 32 then
						return storePcall2(stack, directPcall(fn, stack[ra2]))
					end
					local savedVarargs = cachedVarargSlots
					cachedPcallDepth = savedDepth + 1
					local ok, r1 = hostXpcall(fn, directErrHandler, stack[ra2])
					cachedPcallDepth = savedDepth
					if ok then
						stack[ra], stack[ra1] =
							true, if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
						return afterCont(stack)
					end
					cachedVarargSlots = savedVarargs
					return finishFastPcallErr(stack, ra, ra1, 2, fn, r1, afterCont)
				end
			else
				return function(stack: Registers): Handler?
					local fn = stack[ra1]
					local savedDepth = cachedPcallDepth
					if savedDepth >= 32 then
						return storePcall2(stack, directPcall(fn, stack[ra2], stack[ra3]))
					end
					local savedVarargs = cachedVarargSlots
					cachedPcallDepth = savedDepth + 1
					local ok, r1 = hostXpcall(fn, directErrHandler, stack[ra2], stack[ra3])
					cachedPcallDepth = savedDepth
					if ok then
						stack[ra], stack[ra1] =
							true, if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
						return afterCont(stack)
					end
					cachedVarargSlots = savedVarargs
					return finishFastPcallErr(stack, ra, ra1, 2, fn, r1, afterCont)
				end
			end
		end

		local innerFast = DirectCallFast.pcall(ra, nargs, afterCont, fallbackFn, nil, nil, nil, nil)
		return function(stack: Registers): Handler?
			if rawget(checkEnv, "pcall") ~= expectedPcallRaw or (ctx :: ModuleContext).policyEpoch ~= compiledEpoch then
				return fallbackFn
			end
			return innerFast(stack)
		end
	end

	local function pcallDeepN(
		stack: Registers,
		ra: number,
		nargs: number,
		nrets: number,
		fn: any,
		afterCont: Handler
	): Handler?
		local ra1, ra2, ra3 = ra + 1, ra + 2, ra + 3
		local okD, r1D, r2D, r3D
		if nargs == 0 then
			okD, r1D, r2D, r3D = directPcall(fn)
		elseif nargs == 1 then
			okD, r1D, r2D, r3D = directPcall(fn, stack[ra2])
		else
			okD, r1D, r2D, r3D = directPcall(fn, stack[ra2], stack[ra3])
		end
		if okD == MULTRET_BRIDGE then
			local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
			okD, r1D, r2D, r3D = true, bBuf[bOff + 1], bBuf[bOff + 2], bBuf[bOff + 3]
		end
		if nrets == 1 then
			stack[ra] = okD
		elseif nrets == 3 then
			stack[ra], stack[ra1], stack[ra2] = okD, r1D, r2D
		else
			stack[ra], stack[ra1], stack[ra2], stack[ra3] = okD, r1D, r2D, r3D
		end
		return afterCont(stack)
	end

	DirectCallFast.pcallN = function(
		ra: number,
		nargs: number,
		nrets: number,
		afterCont: Handler,
		fallbackFn: Handler?,
		checkEnv: any,
		expectedPcallRaw: any,
		ctx: ModuleContext?,
		compiledEpoch: number?
	): Handler
		local ra1, ra2, ra3 = ra + 1, ra + 2, ra + 3
		if checkEnv ~= nil then
			local innerFast = DirectCallFast.pcallN(ra, nargs, nrets, afterCont, fallbackFn, nil, nil, nil, nil)
			return function(stack: Registers): Handler?
				if
					rawget(checkEnv, "pcall") ~= expectedPcallRaw
					or (ctx :: ModuleContext).policyEpoch ~= compiledEpoch
				then
					return fallbackFn
				end
				return innerFast(stack)
			end
		end
		if nrets == 1 then
			return function(stack: Registers): Handler?
				local fn = stack[ra1]
				local savedDepth = cachedPcallDepth
				if savedDepth >= 32 then
					return pcallDeepN(stack, ra, nargs, 1, fn, afterCont)
				end
				local savedVarargs = cachedVarargSlots
				cachedPcallDepth = savedDepth + 1
				local ok, r1
				if nargs == 0 then
					ok, r1 = hostXpcall(fn, directErrHandler)
				elseif nargs == 1 then
					ok, r1 = hostXpcall(fn, directErrHandler, stack[ra2])
				else
					ok, r1 = hostXpcall(fn, directErrHandler, stack[ra2], stack[ra3])
				end
				cachedPcallDepth = savedDepth
				if ok then
					stack[ra] = true
					return afterCont(stack)
				end
				cachedVarargSlots = savedVarargs
				return finishFastPcallErr(stack, ra, ra1, 1, fn, r1, afterCont)
			end
		elseif nrets == 3 then
			return function(stack: Registers): Handler?
				local fn = stack[ra1]
				local savedDepth = cachedPcallDepth
				if savedDepth >= 32 then
					return pcallDeepN(stack, ra, nargs, 3, fn, afterCont)
				end
				local savedVarargs = cachedVarargSlots
				cachedPcallDepth = savedDepth + 1
				local ok, r1, r2
				if nargs == 0 then
					ok, r1, r2 = hostXpcall(fn, directErrHandler)
				elseif nargs == 1 then
					ok, r1, r2 = hostXpcall(fn, directErrHandler, stack[ra2])
				else
					ok, r1, r2 = hostXpcall(fn, directErrHandler, stack[ra2], stack[ra3])
				end
				cachedPcallDepth = savedDepth
				if ok then
					if r1 ~= MULTRET_BRIDGE then
						stack[ra], stack[ra1], stack[ra2] = true, r1, r2
					else
						local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
						stack[ra], stack[ra1], stack[ra2] = true, bBuf[bOff], bBuf[bOff + 1]
					end
					return afterCont(stack)
				end
				cachedVarargSlots = savedVarargs
				return finishFastPcallErr(stack, ra, ra1, 3, fn, r1, afterCont)
			end
		end
		return function(stack: Registers): Handler?
			local fn = stack[ra1]
			local savedDepth = cachedPcallDepth
			if savedDepth >= 32 then
				return pcallDeepN(stack, ra, nargs, 4, fn, afterCont)
			end
			local savedVarargs = cachedVarargSlots
			cachedPcallDepth = savedDepth + 1
			local ok, r1, r2, r3
			if nargs == 0 then
				ok, r1, r2, r3 = hostXpcall(fn, directErrHandler)
			elseif nargs == 1 then
				ok, r1, r2, r3 = hostXpcall(fn, directErrHandler, stack[ra2])
			else
				ok, r1, r2, r3 = hostXpcall(fn, directErrHandler, stack[ra2], stack[ra3])
			end
			cachedPcallDepth = savedDepth
			if ok then
				if r1 ~= MULTRET_BRIDGE then
					stack[ra], stack[ra1], stack[ra2], stack[ra3] = true, r1, r2, r3
				else
					local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
					stack[ra], stack[ra1], stack[ra2], stack[ra3] = true, bBuf[bOff], bBuf[bOff + 1], bBuf[bOff + 2]
				end
				return afterCont(stack)
			end
			cachedVarargSlots = savedVarargs
			return finishFastPcallErr(stack, ra, ra1, 4, fn, r1, afterCont)
		end
	end

	DirectCallFast.xpcall = function(ra: number, nargs: number, afterCont: Handler): Handler
		local ra1, ra2, ra3 = ra + 1, ra + 2, ra + 3
		if nargs == 2 then
			return function(stack: Registers): Handler?
				local fn, errH = stack[ra1], stack[ra2]
				if resumingDirectCoroutineDepth ~= 0 or type(errH) ~= "function" then
					local okD, r1D = directXpcall(fn, errH)
					if okD ~= MULTRET_BRIDGE then
						stack[ra], stack[ra1] = okD, r1D
					else
						local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
						stack[ra], stack[ra1] = true, bBuf[bOff + 1]
					end
					return afterCont(stack)
				end
				local tm = if fn ~= nil then closureMeta[fn] else nil
				if tm ~= nil and (tm.ctx.hasLimits or tm.ctx.hasWriteLimits) then
					local okD, r1D = directXpcall(fn, errH)
					stack[ra], stack[ra1] = okD, r1D
					return afterCont(stack)
				end
				local savedDepth, savedVarargs = cachedPcallDepth, cachedVarargSlots
				local prevHandler = activeXpcallHandler
				activeXpcallHandler = errH
				local ok, r1 = hostXpcall(fn, directXpcallErrAdapter)
				activeXpcallHandler = prevHandler
				cachedPcallDepth = savedDepth
				if ok then
					stack[ra], stack[ra1] =
						true, if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
					return afterCont(stack)
				end
				cachedVarargSlots = savedVarargs
				stack[ra], stack[ra1] = false, r1
				return afterCont(stack)
			end
		end
		return function(stack: Registers): Handler?
			local fn, errH = stack[ra1], stack[ra2]
			if resumingDirectCoroutineDepth ~= 0 or type(errH) ~= "function" then
				local okD, r1D = directXpcall(fn, errH, stack[ra3])
				if okD ~= MULTRET_BRIDGE then
					stack[ra], stack[ra1] = okD, r1D
				else
					local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
					stack[ra], stack[ra1] = true, bBuf[bOff + 1]
				end
				return afterCont(stack)
			end
			local tm = if fn ~= nil then closureMeta[fn] else nil
			if tm ~= nil and (tm.ctx.hasLimits or tm.ctx.hasWriteLimits) then
				local okD, r1D = directXpcall(fn, errH, stack[ra3])
				stack[ra], stack[ra1] = okD, r1D
				return afterCont(stack)
			end
			local savedDepth, savedVarargs = cachedPcallDepth, cachedVarargSlots
			local prevHandler = activeXpcallHandler
			activeXpcallHandler = errH
			local ok, r1 = hostXpcall(fn, directXpcallErrAdapter, stack[ra3])
			activeXpcallHandler = prevHandler
			cachedPcallDepth = savedDepth
			if ok then
				stack[ra], stack[ra1] =
					true, if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
				return afterCont(stack)
			end
			cachedVarargSlots = savedVarargs
			stack[ra], stack[ra1] = false, r1
			return afterCont(stack)
		end
	end

	local hostCoCreateFn: ((...any) -> ...any)? = if type(hostCoroutine) == "table" then hostCoroutine.create else nil
	local hostCoResumeFn: ((...any) -> ...any)? = if type(hostCoroutine) == "table" then hostCoroutine.resume else nil
	local hostCoYieldFn: ((...any) -> ...any)? = if type(hostCoroutine) == "table" then hostCoroutine.yield else nil
	if hostCoCreateFn ~= nil and directCoroutine ~= nil then
		local createRaw: (...any) -> ...any = hostCoCreateFn
		DirectCallFast.dcCreate = directCoroutine.create
		DirectCallFast.create = function(ra: number, afterCont: Handler): Handler
			local ra1 = ra + 1
			return function(stack: Registers): Handler?
				stack[ra] = createRaw(stack[ra1])
				return afterCont(stack)
			end
		end
	end
	if hostCoResumeFn ~= nil and directCoroutine ~= nil then
		local resumeRaw: (...any) -> ...any = hostCoResumeFn
		local dcResumeRef: (...any) -> ...any = directCoroutine.resume
		DirectCallFast.dcResume = dcResumeRef
		local function finishResumeErr(
			stack: Registers,
			ra: number,
			ra1: number,
			co: any,
			r1: any,
			afterCont: Handler
		): Handler?
			if lastRawErrThread == co then
				local savedRaw = lastRawErrVal
				lastRawErrThread, lastRawErrVal = nil, nil
				if r1 == savedRaw then
					directErrWasRaw = true
					stack[ra], stack[ra1] = false, r1
					return afterCont(stack)
				end
			end
			if not (type(r1) == "string" and string.sub(r1, 1, 14) == "cannot resume ") then
				r1 = formatDirectError(r1, co)
			end
			stack[ra], stack[ra1] = false, r1
			return afterCont(stack)
		end
		local function resumeSlow(
			stack: Registers,
			ra: number,
			ra1: number,
			co: thread,
			hasArg: boolean,
			arg: any,
			afterCont: Handler
		): Handler?
			local prevPcallD = cachedPcallDepth
			local coPcallD = if pcallYieldedCount > 0 then pcallDepthByThread[co] else nil
			cachedPcallDepth = coPcallD or 0
			resumingDirectCoroutineDepth += 1
			local ok, r1
			if hasArg then
				ok, r1 = resumeRaw(co, arg)
			else
				ok, r1 = resumeRaw(co)
			end
			resumingDirectCoroutineDepth -= 1
			local endPcallD = cachedPcallDepth
			if endPcallD > 0 then
				if coPcallD == nil then
					pcallYieldedCount += 1
				end
				pcallDepthByThread[co] = endPcallD
			elseif coPcallD ~= nil then
				pcallDepthByThread[co] = nil
				pcallYieldedCount -= 1
			end
			cachedPcallDepth = prevPcallD
			if ok then
				stack[ra], stack[ra1] =
					true, if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
				return afterCont(stack)
			end
			return finishResumeErr(stack, ra, ra1, co, r1, afterCont)
		end
		DirectCallFast.resume = function(ra: number, nargs: number, afterCont: Handler): Handler
			local ra1, ra2 = ra + 1, ra + 2
			if nargs == 1 then
				return function(stack: Registers): Handler?
					local co = stack[ra1]
					if type(co) ~= "thread" then
						stack[ra], stack[ra1] = dcResumeRef(co)
						return afterCont(stack)
					end
					if pcallYieldedCount == 0 and cachedPcallDepth == 0 then
						resumingDirectCoroutineDepth += 1
						local ok, r1 = resumeRaw(co)
						resumingDirectCoroutineDepth -= 1
						if cachedPcallDepth > 0 then
							pcallYieldedCount += 1
							pcallDepthByThread[co] = cachedPcallDepth
							cachedPcallDepth = 0
						end
						if ok then
							stack[ra], stack[ra1] =
								true,
								if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							return afterCont(stack)
						end
						return finishResumeErr(stack, ra, ra1, co, r1, afterCont)
					end
					return resumeSlow(stack, ra, ra1, co, false, nil, afterCont)
				end
			end
			return function(stack: Registers): Handler?
				local co = stack[ra1]
				if type(co) ~= "thread" then
					stack[ra], stack[ra1] = dcResumeRef(co, stack[ra2])
					return afterCont(stack)
				end
				if pcallYieldedCount == 0 and cachedPcallDepth == 0 then
					resumingDirectCoroutineDepth += 1
					local ok, r1 = resumeRaw(co, stack[ra2])
					resumingDirectCoroutineDepth -= 1
					if cachedPcallDepth > 0 then
						pcallYieldedCount += 1
						pcallDepthByThread[co] = cachedPcallDepth
						cachedPcallDepth = 0
					end
					if ok then
						stack[ra], stack[ra1] =
							true, if r1 ~= MULTRET_BRIDGE then r1 else (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
						return afterCont(stack)
					end
					return finishResumeErr(stack, ra, ra1, co, r1, afterCont)
				end
				return resumeSlow(stack, ra, ra1, co, true, stack[ra2], afterCont)
			end
		end
	end
	if hostCoYieldFn ~= nil and directCoroutine ~= nil then
		local yieldRaw: (...any) -> ...any = hostCoYieldFn
		local dcYieldRef: (...any) -> ...any = directCoroutine.yield
		DirectCallFast.dcYield = dcYieldRef
		DirectCallFast.yield = function(ra: number, nrets: number, afterCont: Handler, nextIsLatch: boolean?): Handler
			local ra1 = ra + 1
			if nrets == 0 then
				if nextIsLatch then
					return function(stack: Registers): Handler?
						if
							resumingDirectCoroutineDepth > 0
							or directBoundaryThread == nil
							or coRunning() ~= directBoundaryThread
						then
							yieldRaw(stack[ra1])
						else
							dcYieldRef(stack[ra1])
						end
						return LATCH_RET
					end
				end
				return function(stack: Registers): Handler?
					if
						resumingDirectCoroutineDepth > 0
						or directBoundaryThread == nil
						or coRunning() ~= directBoundaryThread
					then
						yieldRaw(stack[ra1])
					else
						dcYieldRef(stack[ra1])
					end
					return afterCont(stack)
				end
			end
			return function(stack: Registers): Handler?
				local r1 = if resumingDirectCoroutineDepth > 0
						or directBoundaryThread == nil
						or coRunning() ~= directBoundaryThread
					then yieldRaw(stack[ra1])
					else dcYieldRef(stack[ra1])
				stack[ra] = if r1 == MULTRET_BRIDGE then (bridgeRef[1] :: { any })[bridgeRef[2] :: number] else r1
				return afterCont(stack)
			end
		end
	end
	DirectCallFast.isPureHostC = function(fn: any): boolean
		return hostDebugInfo ~= nil and type(fn) == "function" and (hostDebugInfo :: any)(fn, "s") == "[C]"
	end
	DirectCallFast.hostC = function(
		fn: (...any) -> ...any,
		a: number,
		nargs: number,
		nrets: number,
		callCont: Handler,
		nextIsLatch: boolean,
		isTailRet1: boolean
	): Handler?
		local a1, a2, a3, a4 = a + 1, a + 2, a + 3, a + 4
		if nrets == 1 then
			local dstSlot = if isTailRet1 then 1 else a
			local nextOpt: Handler? = if isTailRet1 or nextIsLatch then nil else callCont
			local termRet: Handler? = if isTailRet1 then nil else LATCH_RET
			if nargs == 0 then
				return function(stack: Registers): Handler?
					stack[dstSlot] = fn()
					return if nextOpt ~= nil then nextOpt(stack) else termRet
				end
			elseif nargs == 1 then
				return function(stack: Registers): Handler?
					stack[dstSlot] = fn(stack[a1])
					return if nextOpt ~= nil then nextOpt(stack) else termRet
				end
			elseif nargs == 2 then
				return function(stack: Registers): Handler?
					stack[dstSlot] = fn(stack[a1], stack[a2])
					return if nextOpt ~= nil then nextOpt(stack) else termRet
				end
			elseif nargs == 3 then
				return function(stack: Registers): Handler?
					stack[dstSlot] = fn(stack[a1], stack[a2], stack[a3])
					return if nextOpt ~= nil then nextOpt(stack) else termRet
				end
			elseif nargs == 4 then
				return function(stack: Registers): Handler?
					stack[dstSlot] = fn(stack[a1], stack[a2], stack[a3], stack[a4])
					return if nextOpt ~= nil then nextOpt(stack) else termRet
				end
			end
		elseif nrets == 0 then
			local nextOpt: Handler? = if nextIsLatch then nil else callCont
			if nargs == 1 then
				return function(stack: Registers): Handler?
					fn(stack[a1])
					return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
				end
			elseif nargs == 2 then
				return function(stack: Registers): Handler?
					fn(stack[a1], stack[a2])
					return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
				end
			elseif nargs == 3 then
				return function(stack: Registers): Handler?
					fn(stack[a1], stack[a2], stack[a3])
					return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
				end
			elseif nargs == 4 then
				return function(stack: Registers): Handler?
					fn(stack[a1], stack[a2], stack[a3], stack[a4])
					return if nextOpt ~= nil then nextOpt(stack) else LATCH_RET
				end
			end
		elseif nrets == 2 then
			if nargs == 1 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1] = fn(stack[a1])
					return callCont(stack)
				end
			elseif nargs == 2 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1] = fn(stack[a1], stack[a2])
					return callCont(stack)
				end
			elseif nargs == 3 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1] = fn(stack[a1], stack[a2], stack[a3])
					return callCont(stack)
				end
			elseif nargs == 4 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1] = fn(stack[a1], stack[a2], stack[a3], stack[a4])
					return callCont(stack)
				end
			end
		elseif nrets == 3 then
			if nargs == 1 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1], stack[a2] = fn(stack[a1])
					return callCont(stack)
				end
			elseif nargs == 2 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1], stack[a2] = fn(stack[a1], stack[a2])
					return callCont(stack)
				end
			elseif nargs == 3 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1], stack[a2] = fn(stack[a1], stack[a2], stack[a3])
					return callCont(stack)
				end
			elseif nargs == 4 then
				return function(stack: Registers): Handler?
					stack[a], stack[a1], stack[a2] = fn(stack[a1], stack[a2], stack[a3], stack[a4])
					return callCont(stack)
				end
			end
		end
		return nil
	end
end

-- Direct unwrapped standard table for Tier-1 clean environments.
local hostTableClear: ((any) -> ())? = hostTable.clear
local function directTableClear(tbl: any)
	if type(tbl) == "table" and envContexts[tbl] ~= nil then
		RuntimeEnv.invalidateEnvAll(nil, tbl)
	end
	if hostTableClear ~= nil then
		hostTableClear(tbl)
	end
end
local function directTableUnpack(list: any, iArg: any?, jArg: any?): ...any
	if type(list) == "table" then
		local i = if iArg == nil then 1 else (tonumber(iArg) or 1)
		local j = if jArg == nil then hostRawlen(list) else (tonumber(jArg) or 0)
		local cnt = j - i + 1
		local active = getVarargSlots(coRunning())
		if cnt > 0 and active + cnt > MAX_ACTIVE_STACK_SLOTS then
			hostError("too many results to unpack", 0)
		end
	end
	if jArg ~= nil then
		return hostUnpack(list, iArg, jArg)
	elseif iArg ~= nil then
		return hostUnpack(list, iArg)
	end
	return hostUnpack(list)
end
local directTable: { [string]: any } = {}
do
	for k, v in hostTable do
		directTable[k] = v
	end
	if hostTableClear ~= nil then
		directTable.clear = directTableClear
	end
	directTable.unpack = directTableUnpack
	table.freeze(directTable)
end

-- Map RuntimeEnv wrapped stdlib tables/functions back to native C host equivalents for Tier-1 Direct VM.
local DIRECT_UNWRAP: { [any]: any } = {}
do
	local sampleEnv = RuntimeEnv.createEnvironment()
	local sampleCo: { [string]: any }? = sampleEnv.coroutine
	if directCoroutine ~= nil and sampleCo ~= nil then
		DIRECT_UNWRAP[sampleCo] = directCoroutine
		for k, v in sampleCo do
			if directCoroutine[k] ~= nil then
				DIRECT_UNWRAP[v] = directCoroutine[k]
			end
		end
	end
	if sampleEnv.table ~= nil then
		DIRECT_UNWRAP[sampleEnv.table] = directTable
		for k, v in sampleEnv.table do
			if directTable[k] ~= nil then
				DIRECT_UNWRAP[v] = directTable[k]
			end
		end
	end
	if sampleEnv.rawget ~= nil then
		DIRECT_UNWRAP[sampleEnv.rawget] = hostRawget
	end
	if sampleEnv.next ~= nil then
		DIRECT_UNWRAP[sampleEnv.next] = hostNext
	end
	if sampleEnv.pairs ~= nil then
		DIRECT_UNWRAP[sampleEnv.pairs] = hostPairs
	end
	if sampleEnv.unpack ~= nil then
		DIRECT_UNWRAP[sampleEnv.unpack] = directTableUnpack
	end
	if sampleEnv.getmetatable ~= nil then
		DIRECT_UNWRAP[sampleEnv.getmetatable] = function(...: any): any
			if select("#", ...) == 0 then
				return (hostGetmetatable :: any)()
			elseif type((...)) == "string" then
				return "The metatable is locked"
			end
			return (hostGetmetatable :: any)(...)
		end
	end
	if sampleEnv.pcall ~= nil then
		DIRECT_UNWRAP[sampleEnv.pcall] = directPcall
	end
	if sampleEnv.xpcall ~= nil then
		DIRECT_UNWRAP[sampleEnv.xpcall] = directXpcall
	end
	if sampleEnv.error ~= nil then
		DIRECT_UNWRAP[sampleEnv.error] = directError
	end
end

local function unwrapDirectImport(v: any): any
	if v ~= nil then
		local t = type(v)
		if t == "function" or t == "table" then
			local u = DIRECT_UNWRAP[v]
			if u ~= nil then
				return u
			end
			if v == RuntimeEnv.HOST_WRAPPERS[hostXpcall] then
				DIRECT_UNWRAP[v] = directXpcall
				return directXpcall
			end
			return v
		end
	end
	return v
end

-- Per-context static inspection cache stored directly on ctx (avoids weak-key ephemeron cycles).
type DirectModuleInfo = {
	canUse: boolean,
	mutatesStdRoot: boolean,
	usesUnderscoreG: boolean,
	readsNonStdGlobal: boolean,
	usedStdRoots: { string },
	selfCapturedProtos: { [number]: boolean },
}

local function analyzeModule(ctx: ModuleContext): DirectModuleInfo
	local cached: DirectModuleInfo? = (ctx :: any).directInfo
	if cached ~= nil then
		return cached
	end
	local usesIntrospection = false
	local usesCoroutine = false
	local usesSetmetatable = false
	local mutatesStdRoot = false
	local usesUnderscoreG = false
	local readsNonStdGlobal = false
	local usedRootsSet: { [string]: boolean } = {}
	local usedStdRoots: { string } = {}
	local selfCapturedProtos: { [number]: boolean } = {}
	local allProtos = ctx.protos
	for _, proto in allProtos do
		local kValues = proto.kValues
		for i = 1, #kValues do
			local kv = kValues[i]
			if kv == "getfenv" or kv == "setfenv" or kv == "debug" or kv == "newproxy" then
				usesIntrospection = true
				break
			elseif kv == "coroutine" then
				usesCoroutine = true
			elseif kv == "setmetatable" then
				usesSetmetatable = true
			elseif kv == "_G" then
				usesUnderscoreG = true
			end
		end
		if usesIntrospection or (usesCoroutine and usesSetmetatable) then
			usesIntrospection = true
			break
		end
		local code = proto.code
		local clen = #code
		local childProtos = proto.p
		local pc = 1
		while pc <= clen do
			local insn = code[pc]
			local op = bit32.band(insn, 0xff)
			if
				op == LOP_COVERAGE
				or op == OP.LOP_GETUDATAKS
				or op == OP.LOP_SETUDATAKS
				or op == OP.LOP_NAMECALLUDATA
			then
				usesIntrospection = true
				break
			elseif op == LOP_SETGLOBAL then
				local aux = code[pc + 1]
				local key = kValues[aux + 1]
				if
					key ~= nil
					and (SAFE_INVALIDATION_KEYS[key] ~= nil or (type(key) == "string" and ROOT_BITS[key] ~= nil))
				then
					mutatesStdRoot = true
				end
			elseif op == LOP_GETGLOBAL then
				local aux = code[pc + 1]
				local key = kValues[aux + 1]
				if type(key) == "string" and (ROOT_BITS[key] ~= nil or RuntimeEnv.SAFE_ROOT_VALUES[key] ~= nil) then
					if not usedRootsSet[key] then
						usedRootsSet[key] = true
						usedStdRoots[#usedStdRoots + 1] = key
					end
				else
					readsNonStdGlobal = true
				end
			elseif op == LOP_GETIMPORT then
				local iid = code[pc + 1]
				local _, id0 = BytecodeCodec.decomposeImportId(iid)
				local k0 = kValues[id0 + 1]
				if type(k0) == "string" and (ROOT_BITS[k0] ~= nil or RuntimeEnv.SAFE_ROOT_VALUES[k0] ~= nil) then
					if not usedRootsSet[k0] then
						usedRootsSet[k0] = true
						usedStdRoots[#usedStdRoots + 1] = k0
					end
				else
					readsNonStdGlobal = true
				end
			elseif op == LOP_NEWCLOSURE or op == LOP_DUPCLOSURE then
				local aRaw = bit32.band(bit32.rshift(insn, 8), 0xff)
				local dRaw = bit32.rshift(insn, 16)
				local cp = if op == LOP_NEWCLOSURE
					then allProtos[childProtos[dRaw + 1] + 1]
					else allProtos[kValues[dRaw + 1] + 1]
				if cp ~= nil and cp.nups >= 1 and cp.nups <= 3 then
					for ui = 1, cp.nups do
						local capInsn = code[pc + ui]
						if
							type(capInsn) == "number"
							and bit32.band(capInsn, 0xff) == LOP_CAPTURE
							and bit32.band(bit32.rshift(capInsn, 8), 0xff) == LCT_VAL
							and bit32.band(bit32.rshift(capInsn, 16), 0xff) == aRaw
						then
							selfCapturedProtos[cp.id] = true
							break
						end
					end
				end
			end
			pc += 1 + buffer.readu8(TWO_WORD_OP, op)
		end
		if usesIntrospection then
			break
		end
	end
	local info: DirectModuleInfo = {
		canUse = not usesIntrospection,
		mutatesStdRoot = mutatesStdRoot,
		usesUnderscoreG = usesUnderscoreG,
		readsNonStdGlobal = readsNonStdGlobal,
		usedStdRoots = usedStdRoots,
		selfCapturedProtos = selfCapturedProtos,
	}
	(ctx :: any).directInfo = info
	return info
end

local function canUseDirect(ctx: ModuleContext): boolean
	if
		ctx.hasLimits
		or ctx.hasWriteLimits
		or ctx.hasDebugHooks
		or ctx.needsHostWrappers
		or ctx.blockStringMethods
		or ctx.coverage ~= nil
		or ctx.getGlobal ~= nil
		or ctx.setGlobal ~= nil
		or ctx.interrupt ~= nil
		or (not cleanVmEnvs[ctx.env] and getmetatable(ctx.env :: any) ~= nil)
	then
		return false
	end
	return analyzeModule(ctx).canUse
end

-- Injected Threaded module / lazy loader for runtime policy-epoch deopt (breaks require cycle).
local cachedThreaded: any = nil
local threadedLoader: (() -> any)? = nil
local function registerThreaded(mod: any)
	cachedThreaded = mod
end
local function registerThreadedLoader(loader: () -> any)
	threadedLoader = loader
end
getThreaded = function(): any
	if cachedThreaded == nil and threadedLoader ~= nil then
		cachedThreaded = (threadedLoader :: () -> any)()
	end
	return cachedThreaded
end

-- Pooled flat compile scratch buffers for compileDirectProto (re-entrancy guarded; single top-level local).
local function newCompilePool(): any
	return {
		inUse = false,
		insOp = table.create(256) :: { [number]: number },
		insA = table.create(256) :: { [number]: number },
		insB = table.create(256) :: { [number]: number },
		insC = table.create(256) :: { [number]: number },
		insD = table.create(256) :: { [number]: number },
		insK = table.create(256) :: { [number]: any },
		insUvMut = table.create(256) :: { [number]: boolean? },
		nextPcOf = table.create(256) :: { [number]: number },
		jumpTargets = table.create(256) :: { [number]: boolean },
		pcList = table.create(256) :: { number },
		loopByPrep = table.create(256) :: { [number]: any },
		loopByLatch = table.create(256) :: { [number]: any },
		whileByHead = {} :: { [number]: any },
		dupWhileHead = {} :: { [number]: boolean },
		enclosingLoop = table.create(256) :: { [number]: any },
		allSpans = table.create(16) :: { any },
		staticCallee = {} :: { [number]: any },
		regStatic = {} :: { [number]: any },
		compiledOps = table.create(256) :: { [number]: Handler },
		chainDepth = table.create(256) :: { [number]: number },
		noTrampolineAt = table.create(256) :: { [number]: boolean },
		fusedTail = table.create(256) :: { [number]: boolean },
		fusedHead = table.create(256) :: { [number]: boolean },
		pendingLinks = table.create(16) :: { { targetPc: number, linkFn: (Handler) -> () } },
		i1 = { pc = 0, op = 0, a = 0, b = 0, c = 0, d = 0, k = nil, uvMut = nil } :: DecodedInsn,
		i2 = { pc = 0, op = 0, a = 0, b = 0, c = 0, d = 0, k = nil, uvMut = nil } :: DecodedInsn,
		i3 = { pc = 0, op = 0, a = 0, b = 0, c = 0, d = 0, k = nil, uvMut = nil } :: DecodedInsn,
	}
end
local COMPILE_POOL = newCompilePool()

local function closeOpenUpvals(stack: Registers, fromSlot: number)
	local open: any = stack[4]
	if open == nil then
		return
	end
	if open[1] == stack then
		if open[2] >= fromSlot then
			open[3], open[1], open[2] = stack[open[2]], open, 3
			stack[4] = nil
		end
		return
	end
	local openMap: { [number]: Upval } = open
	local remaining = false
	for slot, uv in openMap do
		if slot >= fromSlot then
			uv[3], uv[1], uv[2] = stack[slot], uv, 3
			openMap[slot] = nil :: any
		else
			remaining = true
		end
	end
	if not remaining then
		stack[4] = nil
	end
end

closeAllUpvals = function(stack: Registers)
	local open: any = stack[4]
	if open == nil then
		return
	end
	if open[1] == stack then
		open[3], open[1], open[2] = stack[open[2]], open, 3
		stack[4] = nil
	else
		for slot, uv in open :: { [number]: Upval } do
			uv[3], uv[1], uv[2] = stack[slot], uv, 3
		end
		stack[4] = nil
	end
	if resumingDirectCoroutineDepth > 0 then
		local openSet = openStacksByThread[coRunning()]
		if openSet ~= nil then
			openSet[stack] = nil :: any
		end
	end
end

local function captureOpenUpval(stack: Registers, slot: number): Upval
	local open: any = stack[4]
	if open == nil then
		local uv: Upval = { stack, slot, false }
		stack[4] = uv
		if resumingDirectCoroutineDepth > 0 then
			local co = coRunning()
			local openSet = openStacksByThread[co]
			if openSet == nil then
				openSet = setmetatable({}, { __mode = "k" }) :: any
				openStacksByThread[co] = openSet
			end
			(openSet :: { [Registers]: boolean })[stack] = true
		end
		return uv
	end
	if open[1] == stack then
		if open[2] == slot then
			return open
		end
		local uv: Upval = { stack, slot, false }
		stack[4] = { [open[2]] = open, [slot] = uv }
		return uv
	end
	local openMap: { [number]: Upval } = open
	local existing = openMap[slot]
	if existing ~= nil then
		return existing
	end
	local uv: Upval = { stack, slot, false }
	openMap[slot] = uv
	return uv
end

-- Unpack multret values from host call into stack[a..] and update stack[5] (top).
local function storeMultret(stack: Registers, a: number, ...: any)
	local n = select("#", ...)
	if n == 0 then
		stack[5] = a
		return
	elseif n == 1 then
		stack[a] = ...
		stack[5] = a + 1
		return
	elseif n == 2 then
		local r1, r2 = ...
		stack[a], stack[a + 1], stack[5] = r1, r2, a + 2
		return
	elseif n == 3 then
		local r1, r2, r3 = ...
		stack[a], stack[a + 1], stack[a + 2], stack[5] = r1, r2, r3, a + 3
		return
	elseif n == 4 then
		local r1, r2, r3, r4 = ...
		if r1 == MULTRET_BRIDGE then
			local b = r2 :: { any }
			local o = (r3 :: number) - 1
			local c = r4 :: number
			for i = 1, c do
				stack[a + i - 1] = b[o + i]
			end
			stack[5] = a + c
			return
		end
		stack[a], stack[a + 1], stack[a + 2], stack[a + 3], stack[5] = r1, r2, r3, r4, a + 4
		return
	end
	local packed = table.pack(...)
	for i = 1, n do
		stack[a + i - 1] = packed[i]
	end
	stack[5] = a + n
end

local function storeFixedRets(stack: Registers, a: number, nrets: number, ...: any)
	if (...) == MULTRET_BRIDGE and select("#", ...) == 4 then
		local _, buf, off, cnt = ...
		local b = buf :: { any }
		local o = (off :: number) - 1
		local c = cnt :: number
		local lim = if nrets < c then nrets else c
		for i = 1, lim do
			stack[a + i - 1] = b[o + i]
		end
		for i = lim + 1, nrets do
			stack[a + i - 1] = nil
		end
		return
	end
	for i = 1, nrets do
		stack[a + i - 1] = select(i, ...)
	end
end

-- Compiled Direct proto cache per ModuleContext (weak-keyed on ctx).
type DirectCompiledProto = {
	epoch: number,
	env: { [any]: any },
	entry: Handler,
	proto: Proto,
	pdata: PredecodedProto?,
	maxstacksize: number,
	numparams: number,
	isvararg: boolean,
	needsZero: boolean,
	fixedRetKind: number, -- 0 = void, 1 = single ret, 2 = two rets, -1 = general
	multiUnboxed: number, -- 0 = normal, 2 = 2 unboxed LCT_VAL upvals, 3 = 3 unboxed LCT_VAL upvals
	makeClosure: (...any) -> (...any) -> ...any,
}

local DirectProtoHelpers: { [string]: any }
local compileDirectProto: (ctx: ModuleContext, proto: Proto, env: { [any]: any }) -> DirectCompiledProto

local function getDirectProto(ctx: ModuleContext, proto: Proto, env: { [any]: any }): DirectCompiledProto
	local byId: { [number]: DirectCompiledProto }? = (ctx :: any).directProtos
	if byId == nil then
		local fresh: { [number]: DirectCompiledProto } = {}
		(ctx :: any).directProtos = fresh
		byId = fresh
	end
	local tbl = byId :: { [number]: DirectCompiledProto }
	local idx = proto.id + 1
	local existing = tbl[idx]
	if existing ~= nil and existing.epoch == ctx.policyEpoch and existing.env == env then
		return existing
	end
	local compiled = compileDirectProto(ctx, proto, env)
	tbl[idx] = compiled
	return compiled
end

-- Unified direct fastcall Handler builder using literal host builtin calls so host Luau -O2
-- emits native FASTCALL1/2/2K/3 instructions and --codegen lowers them to native CPU/SIMD ops.
local function makeDirectFastcallHandler(
	ctx: ModuleContext,
	env: { [any]: any },
	op: number,
	bfid: number,
	bSlot: number,
	cSlot: number,
	dSlot: number,
	kVal: any,
	ra: number,
	callB: number,
	callNresults: number,
	rootBit: number,
	fastTableWrite: boolean,
	afterIsLatch: boolean,
	chainAfter: boolean,
	onAfter: Handler,
	nextFn: Handler,
	tailRetMode: number?,
	chainNext: boolean?
): (Handler?, boolean)
	if rootBit == 0 or bit32.band(ctx.safeRootsMask, rootBit) ~= rootBit then
		return nil, false
	end
	local afterCont: Handler = if chainAfter
		then onAfter
		elseif afterIsLatch then LATCH_HANDLER
		else function(_stack: Registers): Handler?
			return onAfter
		end
	local isOpenRet = callNresults < 0
	local isRet1OrOpen = callNresults == 1 or isOpenRet
	local raPlus1 = ra + 1

	-- 1. Pure unary numeric builtins (literal host calls emit native FASTCALL1; host validates args natively)
	if op == LOP_FASTCALL1 and callB == 2 and isRet1OrOpen then
		if callNresults == 1 then
			if bfid == Builtins.LBF_MATH_ABS then
				return function(stack: Registers): Handler?
					stack[ra] = math.abs(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_FLOOR then
				return function(stack: Registers): Handler?
					stack[ra] = math.floor(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_CEIL then
				return function(stack: Registers): Handler?
					stack[ra] = math.ceil(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_SQRT then
				return function(stack: Registers): Handler?
					stack[ra] = math.sqrt(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_SIN then
				return function(stack: Registers): Handler?
					stack[ra] = math.sin(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_COS then
				return function(stack: Registers): Handler?
					stack[ra] = math.cos(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_BNOT then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.bnot(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_EXP then
				return function(stack: Registers): Handler?
					stack[ra] = math.exp(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_LOG then
				return function(stack: Registers): Handler?
					stack[ra] = math.log(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_TAN then
				return function(stack: Registers): Handler?
					stack[ra] = math.tan(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_ROUND then
				return function(stack: Registers): Handler?
					stack[ra] = math.round(stack[bSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_SIGN then
				return function(stack: Registers): Handler?
					stack[ra] = math.sign(stack[bSlot])
					return afterCont(stack)
				end,
					true
			end
		end
		local unaryNum: ((number) -> number)? = (DirectProtoHelpers.getFastcalls() :: any).PURE_UNARY_NUM_FNS[bfid]
		if unaryNum ~= nil then
			local ufn: (number) -> number = unaryNum
			return function(stack: Registers): Handler?
				stack[ra] = ufn(stack[bSlot])
				if isOpenRet then
					stack[5] = raPlus1
				end
				return afterCont(stack)
			end,
				true
		end
	end

	-- 2. Pure binary numeric builtins (literal host calls emit native FASTCALL2/2K)
	if callB == 3 and isRet1OrOpen then
		if op == LOP_FASTCALL2 and callNresults == 1 then
			if bfid == Builtins.LBF_BIT32_BXOR then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.bxor(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_BAND then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.band(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_BOR then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.bor(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_LSHIFT then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.lshift(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_RSHIFT then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.rshift(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_MIN then
				return function(stack: Registers): Handler?
					stack[ra] = math.min(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_MAX then
				return function(stack: Registers): Handler?
					stack[ra] = math.max(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			end
		elseif op == LOP_FASTCALL2K and callNresults == 1 and type(kVal) == "number" then
			local kvNum: number = kVal
			if bfid == Builtins.LBF_BIT32_BXOR then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.bxor(stack[bSlot], kvNum)
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_BAND then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.band(stack[bSlot], kvNum)
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_BOR then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.bor(stack[bSlot], kvNum)
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_LSHIFT then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.lshift(stack[bSlot], kvNum)
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BIT32_RSHIFT then
				return function(stack: Registers): Handler?
					stack[ra] = bit32.rshift(stack[bSlot], kvNum)
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_MIN then
				return function(stack: Registers): Handler?
					stack[ra] = math.min(stack[bSlot], kvNum)
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_MATH_MAX then
				return function(stack: Registers): Handler?
					stack[ra] = math.max(stack[bSlot], kvNum)
					return afterCont(stack)
				end,
					true
			end
		end
		local binaryNum: ((number, number) -> number)? = (DirectProtoHelpers.getFastcalls() :: any).PURE_BINARY_NUM_FNS[bfid]
		if binaryNum ~= nil then
			local bfn: (number, number) -> number = binaryNum
			if op == LOP_FASTCALL2 then
				return function(stack: Registers): Handler?
					stack[ra] = bfn(stack[bSlot], stack[cSlot])
					if isOpenRet then
						stack[5] = raPlus1
					end
					return afterCont(stack)
				end,
					true
			elseif op == LOP_FASTCALL2K and type(kVal) == "number" then
				local kvNum: number = kVal
				return function(stack: Registers): Handler?
					stack[ra] = bfn(stack[bSlot], kvNum)
					if isOpenRet then
						stack[5] = raPlus1
					end
					return afterCont(stack)
				end,
					true
			end
		end
	end

	-- 2b. math.clamp + bit32.extract / extractk / replace
	if bfid == Builtins.LBF_MATH_CLAMP and op == LOP_FASTCALL3 and callB == 4 and callNresults == 1 then
		return function(stack: Registers): Handler?
			stack[ra] = math.clamp(stack[bSlot], stack[cSlot], stack[dSlot])
			return afterCont(stack)
		end,
			true
	elseif
		bfid == Builtins.LBF_BIT32_EXTRACTK
		and op == LOP_FASTCALL2K
		and (callB == 3 or callB == 4)
		and isRet1OrOpen
		and type(kVal) == "number"
		and kVal == kVal
	then
		local fw = math.floor(kVal)
		local field = bit32.band(fw, 31)
		local width = bit32.rshift(fw, 5) + 1
		if fw >= 0 and fw < 1024 and field + width <= 32 then
			return function(stack: Registers): Handler?
				stack[ra] = bit32.extract(stack[bSlot], field, width)
				if isOpenRet then
					stack[5] = raPlus1
				end
				return afterCont(stack)
			end,
				true
		end
	elseif bfid == Builtins.LBF_BIT32_EXTRACT and isRet1OrOpen then
		if op == LOP_FASTCALL3 and callB == 4 then
			return function(stack: Registers): Handler?
				stack[ra] = bit32.extract(stack[bSlot], stack[cSlot], stack[dSlot])
				if isOpenRet then
					stack[5] = raPlus1
				end
				return afterCont(stack)
			end,
				true
		elseif op == LOP_FASTCALL2 and callB == 3 then
			return function(stack: Registers): Handler?
				stack[ra] = bit32.extract(stack[bSlot], stack[cSlot])
				if isOpenRet then
					stack[5] = raPlus1
				end
				return afterCont(stack)
			end,
				true
		end
	elseif bfid == Builtins.LBF_BIT32_REPLACE and isRet1OrOpen then
		if op == LOP_FASTCALL3 and callB == 4 then
			return function(stack: Registers): Handler?
				stack[ra] = bit32.replace(stack[bSlot], stack[cSlot], stack[dSlot])
				if isOpenRet then
					stack[5] = raPlus1
				end
				return afterCont(stack)
			end,
				true
		elseif op == LOP_FASTCALL and callB == 5 then
			local a1, a2, a3, a4 = ra + 1, ra + 2, ra + 3, ra + 4
			return function(stack: Registers): Handler?
				stack[ra] = bit32.replace(stack[a1], stack[a2], stack[a3], stack[a4])
				if isOpenRet then
					stack[5] = raPlus1
				end
				return afterCont(stack)
			end,
				true
		end
	end

	-- 3. Buffer reads (literal host calls emit native FASTCALL2; host validates buffer/bounds natively)
	local bufRead = BUF_READ_FNS[bfid]
	if bufRead ~= nil and buffer ~= nil and callB == 3 and callNresults == 1 then
		if op == LOP_FASTCALL2 then
			if bfid == Builtins.LBF_BUFFER_READU8 then
				return function(stack: Registers): Handler?
					stack[ra] = buffer.readu8(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BUFFER_READU32 then
				return function(stack: Registers): Handler?
					stack[ra] = buffer.readu32(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BUFFER_READI32 then
				return function(stack: Registers): Handler?
					stack[ra] = buffer.readi32(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BUFFER_READF32 then
				return function(stack: Registers): Handler?
					stack[ra] = buffer.readf32(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			elseif bfid == Builtins.LBF_BUFFER_READF64 then
				return function(stack: Registers): Handler?
					stack[ra] = buffer.readf64(stack[bSlot], stack[cSlot])
					return afterCont(stack)
				end,
					true
			end
			local rfn = bufRead.fn
			return function(stack: Registers): Handler?
				stack[ra] = rfn(stack[bSlot], stack[cSlot])
				return afterCont(stack)
			end,
				true
		elseif op == LOP_FASTCALL2K and type(kVal) == "number" and kVal >= 0 then
			local rfn = bufRead.fn
			local off: number = kVal
			return function(stack: Registers): Handler?
				stack[ra] = rfn(stack[bSlot], off)
				return afterCont(stack)
			end,
				true
		end
	end

	-- 4. Buffer writes (literal host calls emit native FASTCALL3)
	local bufWrite = BUF_WRITE_FNS[bfid]
	if bufWrite ~= nil and buffer ~= nil and op == LOP_FASTCALL3 and callB == 4 and callNresults == 0 then
		if bfid == Builtins.LBF_BUFFER_WRITEU8 then
			if afterIsLatch then
				return function(stack: Registers): Handler?
					buffer.writeu8(stack[bSlot], stack[cSlot], stack[dSlot])
					return LATCH_RET
				end,
					true
			end
			return function(stack: Registers): Handler?
				buffer.writeu8(stack[bSlot], stack[cSlot], stack[dSlot])
				return afterCont(stack)
			end,
				true
		elseif bfid == Builtins.LBF_BUFFER_WRITEU32 then
			if afterIsLatch then
				return function(stack: Registers): Handler?
					buffer.writeu32(stack[bSlot], stack[cSlot], stack[dSlot])
					return LATCH_RET
				end,
					true
			end
			return function(stack: Registers): Handler?
				buffer.writeu32(stack[bSlot], stack[cSlot], stack[dSlot])
				return afterCont(stack)
			end,
				true
		elseif bfid == Builtins.LBF_BUFFER_WRITEF64 then
			if afterIsLatch then
				return function(stack: Registers): Handler?
					buffer.writef64(stack[bSlot], stack[cSlot], stack[dSlot])
					return LATCH_RET
				end,
					true
			end
			return function(stack: Registers): Handler?
				buffer.writef64(stack[bSlot], stack[cSlot], stack[dSlot])
				return afterCont(stack)
			end,
				true
		end
		local wfn = bufWrite.fn
		return function(stack: Registers): Handler?
			wfn(stack[bSlot], stack[cSlot], stack[dSlot])
			return afterCont(stack)
		end,
			true
	end

	-- 5. Vector builtins (literal host calls emit native FASTCALL/SIMD)
	if
		bfid == Builtins.LBF_VECTOR
		and vecLib ~= nil
		and vecLib.create ~= nil
		and op == LOP_FASTCALL3
		and callB == 4
		and callNresults == 1
	then
		return function(stack: Registers): Handler?
			stack[ra] = vector.create(stack[bSlot], stack[cSlot], stack[dSlot])
			return afterCont(stack)
		end,
			true
	end
	local vecBinary = VEC_BINARY_FNS[bfid]
	if vecBinary ~= nil and op == LOP_FASTCALL2 and callB == 3 and callNresults == 1 then
		if bfid == Builtins.LBF_VECTOR_DOT then
			return function(stack: Registers): Handler?
				stack[ra] = vector.dot(stack[bSlot] :: any, stack[cSlot] :: any)
				return afterCont(stack)
			end,
				true
		elseif bfid == Builtins.LBF_VECTOR_CROSS then
			return function(stack: Registers): Handler?
				stack[ra] = vector.cross(stack[bSlot] :: any, stack[cSlot] :: any)
				return afterCont(stack)
			end,
				true
		end
		return function(stack: Registers): Handler?
			stack[ra] = vecBinary(stack[bSlot], stack[cSlot])
			return afterCont(stack)
		end,
			true
	end
	local vecUnary = VEC_UNARY_FNS[bfid]
	if vecUnary ~= nil and op == LOP_FASTCALL1 and callB == 2 and callNresults == 1 then
		if bfid == Builtins.LBF_VECTOR_MAGNITUDE then
			return function(stack: Registers): Handler?
				stack[ra] = vector.magnitude(stack[bSlot] :: any)
				return afterCont(stack)
			end,
				true
		elseif bfid == Builtins.LBF_VECTOR_NORMALIZE then
			return function(stack: Registers): Handler?
				stack[ra] = vector.normalize(stack[bSlot] :: any)
				return afterCont(stack)
			end,
				true
		end
		return function(stack: Registers): Handler?
			stack[ra] = vecUnary(stack[bSlot])
			return afterCont(stack)
		end,
			true
	end
	if
		bfid == Builtins.LBF_VECTOR_LERP
		and vecLib ~= nil
		and vecLib.lerp ~= nil
		and op == LOP_FASTCALL3
		and callB == 4
		and callNresults == 1
	then
		return function(stack: Registers): Handler?
			stack[ra] = (vector :: any).lerp(stack[bSlot], stack[cSlot], stack[dSlot])
			return afterCont(stack)
		end,
			true
	end

	-- 6. Raw table, metatable, table, string, and core builtins (literal host calls)
	if bfid == Builtins.LBF_RAWGET and callB == 3 and callNresults == 1 then
		if op == LOP_FASTCALL2 then
			return function(stack: Registers): Handler?
				local t = stack[bSlot]
				if type(t) == "table" and RuntimeEnv.roProxyData[t] == nil then
					stack[ra] = rawget(t, stack[cSlot])
					return afterCont(stack)
				end
				return nextFn
			end,
				false
		elseif op == LOP_FASTCALL2K then
			return function(stack: Registers): Handler?
				local t = stack[bSlot]
				if type(t) == "table" and RuntimeEnv.roProxyData[t] == nil then
					stack[ra] = rawget(t, kVal)
					return afterCont(stack)
				end
				return nextFn
			end,
				false
		end
	elseif
		bfid == Builtins.LBF_RAWSET
		and op == LOP_FASTCALL3
		and callB == 4
		and (callNresults == 0 or callNresults == 1)
	then
		local ret1 = callNresults == 1
		return function(stack: Registers): Handler?
			local t, k = stack[bSlot], stack[cSlot]
			if
				type(t) == "table"
				and k ~= nil
				and k == k
				and not table.isfrozen(t)
				and t ~= env
				and (fastTableWrite or envContexts[t] == nil)
			then
				rawset(t, k, stack[dSlot])
				if ret1 then
					stack[ra] = t
				end
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif
		bfid == Builtins.LBF_RAWEQUAL
		and (op == LOP_FASTCALL2 or op == LOP_FASTCALL2K)
		and callB == 3
		and callNresults == 1
	then
		if op == LOP_FASTCALL2 then
			return function(stack: Registers): Handler?
				stack[ra] = rawequal(stack[bSlot], stack[cSlot])
				return afterCont(stack)
			end,
				true
		end
		return function(stack: Registers): Handler?
			stack[ra] = rawequal(stack[bSlot], kVal)
			return afterCont(stack)
		end,
			true
	elseif bfid == Builtins.LBF_RAWLEN and op == LOP_FASTCALL1 and callB == 2 and callNresults == 1 then
		return function(stack: Registers): Handler?
			local x = stack[bSlot]
			if type(x) == "table" or type(x) == "string" then
				stack[ra] = rawlen(x)
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif bfid == Builtins.LBF_GETMETATABLE and op == LOP_FASTCALL1 and callB == 2 and callNresults == 1 then
		return function(stack: Registers): Handler?
			local x = stack[bSlot]
			if type(x) == "table" then
				stack[ra] = getmetatable(x)
				return afterCont(stack)
			elseif type(x) == "string" then
				stack[ra] = "The metatable is locked"
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif
		bfid == Builtins.LBF_SETMETATABLE
		and op == LOP_FASTCALL2
		and callB == 3
		and (callNresults == 0 or callNresults == 1 or callNresults < 0)
	then
		local ret1 = callNresults == 1
		if fastTableWrite and (ret1 or isOpenRet) then
			local fbCont: Handler = if chainNext
				then nextFn
				else function(_stack: Registers): Handler?
					return nextFn
				end
			local noFb = chainNext == true
			if tailRetMode == 1 then
				return function(stack: Registers): Handler?
					local t, mt = stack[bSlot], stack[cSlot]
					if type(t) == "table" and (mt == nil or type(mt) == "table") and t ~= env then
						setmetatable(t, mt)
						if mt ~= nil and rawget(mt, "__metatable") ~= nil then
							RuntimeEnv.recordLockedMetatable(t, mt)
						end
						stack[1] = t
						return nil
					end
					return fbCont(stack)
				end,
					noFb
			elseif tailRetMode == 2 then
				return function(stack: Registers): Handler?
					local t, mt = stack[bSlot], stack[cSlot]
					if type(t) == "table" and (mt == nil or type(mt) == "table") and t ~= env then
						setmetatable(t, mt)
						if mt ~= nil and rawget(mt, "__metatable") ~= nil then
							RuntimeEnv.recordLockedMetatable(t, mt)
						end
						stack[1], stack[3] = t, 1
						return nil
					end
					return fbCont(stack)
				end,
					noFb
			end
			return function(stack: Registers): Handler?
				local t, mt = stack[bSlot], stack[cSlot]
				if type(t) == "table" and (mt == nil or type(mt) == "table") and t ~= env then
					setmetatable(t, mt)
					if mt ~= nil and rawget(mt, "__metatable") ~= nil then
						RuntimeEnv.recordLockedMetatable(t, mt)
					end
					if ret1 then
						stack[ra] = t
					else
						stack[ra], stack[5] = t, raPlus1
					end
					return afterCont(stack)
				end
				return fbCont(stack)
			end,
				noFb
		end
		return function(stack: Registers): Handler?
			local t, mt = stack[bSlot], stack[cSlot]
			if
				type(t) == "table"
				and (mt == nil or type(mt) == "table")
				and t ~= env
				and not table.isfrozen(t)
				and (fastTableWrite or envContexts[t] == nil)
			then
				local curMt = getmetatable(t)
				if curMt == nil or (type(curMt) == "table" and rawget(curMt, "__metatable") == nil) then
					setmetatable(t, mt)
					if mt ~= nil and rawget(mt, "__metatable") ~= nil then
						RuntimeEnv.recordLockedMetatable(t, mt)
					end
					if ret1 then
						stack[ra] = t
					elseif isOpenRet then
						stack[ra], stack[5] = t, raPlus1
					end
					return afterCont(stack)
				end
			end
			return nextFn
		end,
			false
	elseif bfid == Builtins.LBF_TABLE_CREATE and op == LOP_FASTCALL1 and callB == 2 and isRet1OrOpen then
		return function(stack: Registers): Handler?
			local n = stack[bSlot]
			if type(n) == "number" and n >= 0 and n <= 65536 and math.floor(n) == n then
				stack[ra] = table.create(n)
				if isOpenRet then
					stack[5] = raPlus1
				end
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif bfid == Builtins.LBF_STRING_LEN and op == LOP_FASTCALL1 and callB == 2 and callNresults == 1 then
		return function(stack: Registers): Handler?
			local s = stack[bSlot]
			if type(s) == "string" then
				stack[ra] = #s
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif bfid == Builtins.LBF_TABLE_INSERT and op == LOP_FASTCALL2 and callB == 3 and callNresults == 0 then
		if afterIsLatch then
			return function(stack: Registers): Handler?
				local t = stack[bSlot]
				if type(t) == "table" and not table.isfrozen(t) and getmetatable(t) == nil then
					table.insert(t, stack[cSlot])
					return LATCH_RET
				end
				return nextFn
			end,
				false
		end
		return function(stack: Registers): Handler?
			local t = stack[bSlot]
			if type(t) == "table" and not table.isfrozen(t) and getmetatable(t) == nil then
				table.insert(t, stack[cSlot])
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif
		bfid == Builtins.LBF_TABLE_CLEAR
		and hostTableClear ~= nil
		and op == LOP_FASTCALL1
		and callB == 2
		and callNresults == 0
	then
		return function(stack: Registers): Handler?
			local t = stack[bSlot]
			if
				type(t) == "table"
				and not table.isfrozen(t)
				and t ~= env
				and (fastTableWrite or envContexts[t] == nil)
			then
				table.clear(t)
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif bfid == Builtins.LBF_TYPE and op == LOP_FASTCALL1 and callB == 2 and callNresults == 1 then
		return function(stack: Registers): Handler?
			stack[ra] = type(stack[bSlot])
			return afterCont(stack)
		end,
			true
	elseif bfid == Builtins.LBF_TYPEOF and op == LOP_FASTCALL1 and callB == 2 and callNresults == 1 then
		return function(stack: Registers): Handler?
			stack[ra] = typeof(stack[bSlot])
			return afterCont(stack)
		end,
			true
	elseif bfid == Builtins.LBF_STRING_BYTE and callNresults == 1 then
		if op == LOP_FASTCALL2 and callB == 3 then
			return function(stack: Registers): Handler?
				local s, idx = stack[bSlot], stack[cSlot]
				if type(s) == "string" and type(idx) == "number" then
					local r = string.byte(s, idx)
					if r ~= nil then
						stack[ra] = r
						return afterCont(stack)
					end
				end
				return nextFn
			end,
				false
		elseif op == LOP_FASTCALL2K and callB == 3 and type(kVal) == "number" then
			local idx: number = kVal
			return function(stack: Registers): Handler?
				local s = stack[bSlot]
				if type(s) == "string" then
					local r = string.byte(s, idx)
					if r ~= nil then
						stack[ra] = r
						return afterCont(stack)
					end
				end
				return nextFn
			end,
				false
		end
	elseif bfid == Builtins.LBF_STRING_CHAR and callNresults == 1 then
		if op == LOP_FASTCALL1 and callB == 2 then
			return function(stack: Registers): Handler?
				stack[ra] = string.char(stack[bSlot])
				return afterCont(stack)
			end,
				true
		elseif op == LOP_FASTCALL2 and callB == 3 then
			return function(stack: Registers): Handler?
				stack[ra] = string.char(stack[bSlot], stack[cSlot])
				return afterCont(stack)
			end,
				true
		elseif op == LOP_FASTCALL3 and callB == 4 then
			return function(stack: Registers): Handler?
				stack[ra] = string.char(stack[bSlot], stack[cSlot], stack[dSlot])
				return afterCont(stack)
			end,
				true
		end
	elseif bfid == Builtins.LBF_STRING_SUB and callNresults == 1 then
		if op == LOP_FASTCALL3 and callB == 4 then
			return function(stack: Registers): Handler?
				stack[ra] = string.sub(stack[bSlot], stack[cSlot], stack[dSlot])
				return afterCont(stack)
			end,
				true
		elseif op == LOP_FASTCALL2 and callB == 3 then
			return function(stack: Registers): Handler?
				stack[ra] = string.sub(stack[bSlot], stack[cSlot])
				return afterCont(stack)
			end,
				true
		elseif op == LOP_FASTCALL2K and callB == 3 and type(kVal) == "number" then
			local i1: number = kVal
			return function(stack: Registers): Handler?
				stack[ra] = string.sub(stack[bSlot], i1)
				return afterCont(stack)
			end,
				true
		end
	elseif bfid == Builtins.LBF_TOSTRING and op == LOP_FASTCALL1 and callB == 2 and isRet1OrOpen then
		if callNresults == 1 then
			return function(stack: Registers): Handler?
				stack[ra] = tostring(stack[bSlot])
				return afterCont(stack)
			end,
				true
		end
		return function(stack: Registers): Handler?
			stack[ra] = tostring(stack[bSlot])
			stack[5] = raPlus1
			return afterCont(stack)
		end,
			true
	elseif bfid == Builtins.LBF_TONUMBER and op == LOP_FASTCALL1 and callB == 2 and callNresults == 1 then
		return function(stack: Registers): Handler?
			local x = stack[bSlot]
			local tx = type(x)
			if tx == "number" then
				stack[ra] = x
				return afterCont(stack)
			elseif tx == "string" then
				stack[ra] = tonumber(x)
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif
		bfid == Builtins.LBF_ASSERT
		and op == LOP_FASTCALL1
		and callB == 2
		and (callNresults == 0 or callNresults == 1)
	then
		local ret1 = callNresults == 1
		return function(stack: Registers): Handler?
			local v = stack[bSlot]
			if v then
				if ret1 then
					stack[ra] = v
				end
				return afterCont(stack)
			end
			return nextFn
		end,
			false
	elseif bfid == Builtins.LBF_SELECT_VARARG and op == LOP_FASTCALL1 and callB == 0 and callNresults == 1 then
		return function(stack: Registers): Handler?
			local sel = stack[bSlot]
			local nv = stack[3] :: number
			if sel == "#" then
				stack[ra] = nv
				return afterCont(stack)
			elseif type(sel) == "number" then
				local idx = if sel >= 0 then math.floor(sel) else math.ceil(sel)
				if idx < 0 then
					idx = nv + 1 + idx
				end
				if idx >= 1 and idx <= nv then
					stack[ra] = (stack[2] :: { any })[idx]
					return afterCont(stack)
				end
			end
			return nextFn
		end,
			false
	end

	-- 7. Fallback to pure stateless Fastcalls.FASTCALL_HANDLERS (e.g. math.frexp/modf, 3-arg min/max/bit32)
	if
		bfid ~= Builtins.LBF_TABLE_UNPACK
		and bfid ~= Builtins.LBF_TABLE_INSERT
		and bfid ~= Builtins.LBF_TABLE_CREATE
		and bfid ~= Builtins.LBF_TABLE_CLEAR
		and bfid ~= Builtins.LBF_RAWSET
		and bfid ~= Builtins.LBF_GETMETATABLE
		and bfid ~= Builtins.LBF_SETMETATABLE
		and bfid ~= Builtins.LBF_SELECT_VARARG
		and bfid ~= Builtins.LBF_RAWGET
		and bfid ~= Builtins.LBF_VECTOR
	then
		local fh = DirectProtoHelpers.getFastcalls().FASTCALL_HANDLERS[bfid]
		if fh ~= nil then
			local handler: (any, any, any, any, number, number, number) -> (number, any, any) = fh
			local function writeFastResult(stack: Registers, rk: number, r1: any, r2: any)
				if rk == 1 then
					if isOpenRet then
						stack[ra], stack[5] = r1, raPlus1
					elseif callNresults >= 1 then
						stack[ra] = r1
						for i = 1, callNresults - 1 do
							stack[ra + i] = nil
						end
					end
				elseif rk == 2 then
					if isOpenRet then
						stack[ra], stack[raPlus1], stack[5] = r1, r2, ra + 2
					else
						if callNresults >= 1 then
							stack[ra] = r1
						end
						if callNresults >= 2 then
							stack[raPlus1] = r2
						end
						for i = 2, callNresults - 1 do
							stack[ra + i] = nil
						end
					end
				elseif rk == 0 then
					if isOpenRet then
						stack[5] = ra
					else
						for i = 0, callNresults - 1 do
							stack[ra + i] = nil
						end
					end
				end
			end
			if op == LOP_FASTCALL1 and callB == 2 then
				return function(stack: Registers): Handler?
					local rk, r1, r2 = handler(nil, stack[bSlot], nil, nil, 1, callNresults, ra)
					if rk >= 0 then
						writeFastResult(stack, rk, r1, r2)
						return afterCont(stack)
					end
					return nextFn
				end,
					false
			elseif (op == LOP_FASTCALL2 or op == LOP_FASTCALL2K) and callB == 3 then
				local isK = op == LOP_FASTCALL2K
				return function(stack: Registers): Handler?
					local rk, r1, r2 =
						handler(nil, stack[bSlot], if isK then kVal else stack[cSlot], nil, 2, callNresults, ra)
					if rk >= 0 then
						writeFastResult(stack, rk, r1, r2)
						return afterCont(stack)
					end
					return nextFn
				end,
					false
			elseif op == LOP_FASTCALL3 and callB == 4 then
				return function(stack: Registers): Handler?
					local rk, r1, r2 = handler(nil, stack[bSlot], stack[cSlot], stack[dSlot], 3, callNresults, ra)
					if rk >= 0 then
						writeFastResult(stack, rk, r1, r2)
						return afterCont(stack)
					end
					return nextFn
				end,
					false
			end
		end
	end
	return nil, false
end

DirectProtoHelpers = {
	hostInext = (ipairs :: any)({}),
	_fastcalls = nil :: any,
	getFastcalls = function(): any
		local fc = DirectProtoHelpers._fastcalls
		if fc == nil then
			fc = require("./Fastcalls")
			DirectProtoHelpers._fastcalls = fc
		end
		return fc
	end,
	fallbackDeopt = function(meta: ClosureMeta, ...: any): ...any
		local threaded = getThreaded()
		local tf = threaded.instantiateClosure(meta.ctx, meta.proto, meta.upvals, meta.env, meta.upvalMutable)
		return tf(...)
	end,
	runGeneralReturn = function(s: Registers, releaseFn: (Registers) -> ()): ...any
		local nrets = s[3] :: number
		if nrets == 0 then
			releaseFn(s)
			return
		elseif nrets == 1 then
			local r1 = s[1]
			releaseFn(s)
			return r1
		elseif nrets == 2 then
			local r1, r2 = s[1], s[2]
			releaseFn(s)
			return r1, r2
		end
		local rStart = s[5] :: number
		if s[4] ~= nil then
			closeAllUpvals(s)
		end
		if nrets == 3 then
			local r1, r2, r3 = s[rStart], s[rStart + 1], s[rStart + 2]
			releaseFn(s)
			return r1, r2, r3
		elseif nrets == 4 then
			local r1, r2, r3, r4 = s[rStart], s[rStart + 1], s[rStart + 2], s[rStart + 3]
			releaseFn(s)
			return r1, r2, r3, r4
		end
		if nrets > 4000 then
			bridgeRef[1], bridgeRef[2] = s, rStart
			return MULTRET_BRIDGE, s, rStart, nrets
		end
		return hostUnpack(s, rStart, rStart + nrets - 1)
	end,
	storeTailMultret = function(stack: Registers, a: number, ...: any)
		local n = select("#", ...)
		if n == 1 then
			stack[1], stack[3] = (...), 1
			return
		elseif n == 2 then
			local r1, r2 = ...
			stack[1], stack[2], stack[3] = r1, r2, 2
			return
		elseif n == 0 then
			stack[3] = 0
			return
		elseif n == 3 then
			local r1, r2, r3 = ...
			stack[a], stack[a + 1], stack[a + 2], stack[3], stack[5] = r1, r2, r3, 3, a
			return
		elseif n == 4 then
			local r1, r2, r3, r4 = ...
			if r1 == MULTRET_BRIDGE then
				local b = r2 :: { any }
				local o = (r3 :: number) - 1
				local c = r4 :: number
				for i = 1, c do
					stack[a + i - 1] = b[o + i]
				end
				stack[3], stack[5] = c, a
				return
			end
			stack[a], stack[a + 1], stack[a + 2], stack[a + 3], stack[3], stack[5] = r1, r2, r3, r4, 4, a
			return
		end
		local packed = table.pack(...)
		for i = 1, n do
			stack[a + i - 1] = packed[i]
		end
		stack[3], stack[5] = n, a
	end,
	buildFornBodyRunner = function(
		aIdx: number,
		bPc: number,
		latchPc: number,
		insOp: { [number]: number },
		insA: { [number]: number },
		insB: { [number]: number },
		insC: { [number]: number },
		insK: { [number]: any },
		nextPcOf: { [number]: number },
		jumpTargets: { [number]: boolean },
		fastLine: (number) -> number
	): (((Registers, number, number, number) -> ())?, number)
		local op1 = insOp[bPc]
		local nxt1 = nextPcOf[bPc]
		if nxt1 == latchPc then
			local ba, bb, bc, bk = insA[bPc], insB[bPc], insC[bPc], insK[bPc]
			if op1 == LOP_ADD then
				if bc == aIdx then
					return function(stack: Registers, init: number, lim: number, step: number)
						for idx = init, lim, step do
							stack[aIdx] = idx
							stack[ba] = stack[bb] + idx
						end
					end,
						bPc
				elseif bb == aIdx then
					return function(stack: Registers, init: number, lim: number, step: number)
						for idx = init, lim, step do
							stack[aIdx] = idx
							stack[ba] = idx + stack[bc]
						end
					end,
						bPc
				end
				return function(stack: Registers, init: number, lim: number, step: number)
					for idx = init, lim, step do
						stack[aIdx] = idx
						stack[ba] = stack[bb] + stack[bc]
					end
				end,
					bPc
			elseif op1 == LOP_SUB then
				return function(stack: Registers, init: number, lim: number, step: number)
					for idx = init, lim, step do
						stack[aIdx] = idx
						stack[ba] = stack[bb] - stack[bc]
					end
				end,
					bPc
			elseif op1 == LOP_MUL then
				return function(stack: Registers, init: number, lim: number, step: number)
					for idx = init, lim, step do
						stack[aIdx] = idx
						stack[ba] = stack[bb] * stack[bc]
					end
				end,
					bPc
			elseif op1 == LOP_ADDK then
				return function(stack: Registers, init: number, lim: number, step: number)
					for idx = init, lim, step do
						stack[aIdx] = idx
						stack[ba] = stack[bb] + bk
					end
				end,
					bPc
			elseif op1 == LOP_SUBK then
				return function(stack: Registers, init: number, lim: number, step: number)
					for idx = init, lim, step do
						stack[aIdx] = idx
						stack[ba] = stack[bb] - bk
					end
				end,
					bPc
			elseif op1 == LOP_MULK then
				return function(stack: Registers, init: number, lim: number, step: number)
					for idx = init, lim, step do
						stack[aIdx] = idx
						stack[ba] = stack[bb] * bk
					end
				end,
					bPc
			end
		elseif not jumpTargets[nxt1] and nextPcOf[nxt1] == latchPc and fastLine(bPc) == fastLine(nxt1) then
			local op2 = insOp[nxt1]
			if op1 == LOP_GETTABLE and op2 == LOP_ADD then
				local a1, b1, c1 = insA[bPc], insB[bPc], insC[bPc]
				local a2, b2, c2 = insA[nxt1], insB[nxt1], insC[nxt1]
				if c1 == aIdx and c2 == a1 and b2 ~= a1 then
					return function(stack: Registers, init: number, lim: number, step: number)
						for idx = init, lim, step do
							stack[aIdx] = idx
							local v = stack[b1][idx]
							stack[a1] = v
							stack[a2] = stack[b2] + v
						end
					end,
						bPc
				elseif c1 == aIdx and b2 == a1 and c2 ~= a1 then
					return function(stack: Registers, init: number, lim: number, step: number)
						for idx = init, lim, step do
							stack[aIdx] = idx
							local v = stack[b1][idx]
							stack[a1] = v
							stack[a2] = v + stack[c2]
						end
					end,
						bPc
				end
				return function(stack: Registers, init: number, lim: number, step: number)
					for idx = init, lim, step do
						stack[aIdx] = idx
						stack[a1] = stack[b1][stack[c1]]
						stack[a2] = stack[b2] + stack[c2]
					end
				end,
					bPc
			end
		end
		return nil, 0
	end,
	NO_FUSE_OPS = {
		[LOP_NEWCLOSURE] = true,
		[LOP_DUPCLOSURE] = true,
		[LOP_CAPTURE] = true,
		[LOP_CMPPROTO] = true,
		[LOP_FASTCALL] = true,
		[LOP_FASTCALL1] = true,
		[LOP_FASTCALL2] = true,
		[LOP_FASTCALL2K] = true,
		[LOP_FASTCALL3] = true,
		[LOP_FASTPCALL] = true,
	} :: { [number]: boolean },
	STRAIGHT_LINE_OPS = {
		[LOP_NOP] = true,
		[LOP_BREAK] = true,
		[LOP_COVERAGE] = true,
		[LOP_PREPVARARGS] = true,
		[LOP_LOADNIL] = true,
		[LOP_LOADB] = true,
		[LOP_LOADN] = true,
		[LOP_LOADK] = true,
		[LOP_LOADKX] = true,
		[LOP_MOVE] = true,
		[LOP_GETGLOBAL] = true,
		[LOP_SETGLOBAL] = true,
		[LOP_GETUPVAL] = true,
		[LOP_SETUPVAL] = true,
		[LOP_CLOSEUPVALS] = true,
		[LOP_GETIMPORT] = true,
		[LOP_GETTABLE] = true,
		[LOP_SETTABLE] = true,
		[LOP_GETTABLEKS] = true,
		[LOP_SETTABLEKS] = true,
		[LOP_GETTABLEN] = true,
		[LOP_SETTABLEN] = true,
		[LOP_NAMECALL] = true,
		[LOP_ADD] = true,
		[LOP_SUB] = true,
		[LOP_MUL] = true,
		[LOP_DIV] = true,
		[LOP_MOD] = true,
		[LOP_POW] = true,
		[LOP_IDIV] = true,
		[LOP_ADDK] = true,
		[LOP_SUBK] = true,
		[LOP_MULK] = true,
		[LOP_DIVK] = true,
		[LOP_MODK] = true,
		[LOP_POWK] = true,
		[LOP_IDIVK] = true,
		[LOP_SUBRK] = true,
		[LOP_DIVRK] = true,
		[LOP_AND] = true,
		[LOP_OR] = true,
		[LOP_ANDK] = true,
		[LOP_ORK] = true,
		[LOP_CONCAT] = true,
		[LOP_NOT] = true,
		[LOP_MINUS] = true,
		[LOP_LENGTH] = true,
		[LOP_NEWTABLE] = true,
		[LOP_DUPTABLE] = true,
		[LOP_SETLIST] = true,
		[LOP_GETVARARGS] = true,
	} :: { [number]: boolean },
}

local function hasHostTaintedEntryArgs(...: any): boolean
	local n = select("#", ...)
	for i = 1, n do
		local v = select(i, ...)
		if isHostTaintType(v) then
			return true
		elseif
			type(v) == "table"
			and (
				hostGetmetatable(v) ~= nil
				or (not hostTable.isfrozen(v) and (envContexts[v] ~= nil or cleanVmEnvs[v] == true))
				or RuntimeEnv.scanForHostWrappers(v, false)
			)
		then
			return true
		end
	end
	return false
end

local function finishHostBoundary(
	co: thread,
	prevDepth: number,
	prevThread: thread?,
	savedPcallDepth: number,
	savedVarargs: number,
	ok: boolean,
	...: any
): ...any
	directEntryDepth = prevDepth
	directBoundaryThread = prevThread
	if prevDepth == 0 then
		directLiveEpoch = 0
	end
	setPcallDepth(co, savedPcallDepth)
	setVarargSlots(co, savedVarargs)
	if prevDepth == 0 then
		rawDirectErrorMain = nil
		lastRawErrThread, lastRawErrVal = nil, nil
		directErrWasRaw = false
		if cachedPcallCo ~= nil then
			pcallDepthByThread[cachedPcallCo] = if cachedPcallDepth == 0 then nil else cachedPcallDepth
			cachedPcallCo = nil
			cachedPcallDepth = 0
		end
		if cachedVarargCo ~= nil then
			varargSlotsByThread[cachedVarargCo] = if cachedVarargSlots == 0 then nil else cachedVarargSlots
			cachedVarargCo = nil
			cachedVarargSlots = 0
		end
		if dirtyPoolCount > 0 then
			for i = 1, dirtyPoolCount do
				dirtyPoolClears[i]()
				dirtyPoolClears[i] = nil :: any
			end
			dirtyPoolCount = 0
		end
	end
	if not ok then
		hostError((...), 0)
	end
	if (...) == MULTRET_BRIDGE and select("#", ...) == 4 then
		local _, buf, off, cnt = ...
		return unpackMultretBridge(buf :: { any }, off :: number, cnt :: number)
	end
	return ...
end

local function runDirectHostBoundary(fn: (...any) -> ...any, ...: any): ...any
	local co = coRunning()
	local prevDepth, prevThread = directEntryDepth, directBoundaryThread
	local savedPcallDepth = getPcallDepth(co)
	local savedVarargs = getVarargSlots(co)
	directEntryDepth = prevDepth + 1
	directLiveEpoch = globalPolicyEpoch
	directBoundaryThread = co
	return finishHostBoundary(
		co,
		prevDepth,
		prevThread,
		savedPcallDepth,
		savedVarargs,
		hostXpcall(fn, directErrHandler, ...)
	)
end

-- Loop map: prepPc -> { latchPc, bodyStartPc, kind, canExit, singleStep, outerLoop }
type LoopSpan = {
	prepPc: number,
	latchPc: number,
	bodyStartPc: number,
	afterLoopPc: number,
	kind: number, -- 1=FORN, 2=INEXT, 3=NEXT, 4=GEN, 5=WHILE(JUMPBACK)
	a: number,
	nvars: number,
	canExit: boolean,
	singleStep: boolean,
	outerLoop: LoopSpan?,
}

-- Module-level compile helpers reading active compile state (zero per-proto compile closures or heap upvals!).
(function()
	local activeCs: any = nil

	local function regMeta(h: Handler, atPc: number): Handler
		handlerProto[h] = activeCs.proto
		handlerPc[h] = atPc
		return h
	end

	local function makeLoopExit(enc: LoopSpan, targetPc: number): Handler
		local outer = enc.outerLoop
		if outer ~= nil then
			if targetPc == outer.latchPc or (outer.kind == 5 and targetPc == outer.bodyStartPc) then
				return function(stack: Registers): Handler?
					stack[6] = LATCH_RET :: any
					return nil
				end
			elseif targetPc < outer.bodyStartPc or targetPc > outer.latchPc then
				local outerExit = makeLoopExit(outer, targetPc)
				return function(stack: Registers): Handler?
					stack[6] = outerExit
					return nil
				end
			end
		end
		local exitFn: Handler = activeCs.compiledOps[targetPc]
		if exitFn == nil then
			table.insert(activeCs.pendingLinks, {
				targetPc = targetPc,
				linkFn = function(h: Handler)
					exitFn = h
				end,
			})
		end
		return function(stack: Registers): Handler?
			stack[6] = exitFn
			return nil
		end
	end

	local function resolveEdge(fromPc: number, targetPc: number, allowChain: boolean): (Handler, boolean, boolean)
		local cs = activeCs
		local enc: LoopSpan? = cs.enclosingLoop[fromPc]
		if enc ~= nil then
			if
				targetPc == enc.latchPc or (enc.kind == 5 and targetPc == enc.bodyStartPc and fromPc > enc.bodyStartPc)
			then
				return LATCH_HANDLER, allowChain, false
			elseif targetPc < enc.bodyStartPc or targetPc > enc.latchPc then
				return makeLoopExit(enc, targetPc), allowChain, false
			end
		end
		local existing = cs.compiledOps[targetPc]
		if existing ~= nil then
			local d = cs.chainDepth[targetPc] or 0
			local chain = allowChain and targetPc > fromPc and d < CHAIN_LIMIT
			return existing, chain, false
		end
		return nil :: any, false, true
	end

	local function linkLater(targetPc: number, setter: (Handler) -> ())
		local cs = activeCs
		local existing = cs.compiledOps[targetPc]
		if existing ~= nil then
			setter(existing)
		else
			table.insert(cs.pendingLinks, { targetPc = targetPc, linkFn = setter })
		end
	end

	local function fastLine(pcAt: number): number
		local cs = activeCs
		if not cs.lineLoaded then
			cs.lineLoaded = true
			local pr: Proto = cs.proto
			if type(pr.lineData) == "string" then
				local linfo, absinfo, gap = RuntimeEnv.getDecodedLineInfo(pr)
				if linfo ~= nil and absinfo ~= nil then
					cs.lineArr, cs.absLineArr, cs.lineGap, cs.lineLen = linfo, absinfo, gap, #linfo
				end
			end
		end
		local lineArr: { number }? = cs.lineArr
		if lineArr ~= nil and pcAt >= 1 and pcAt <= cs.lineLen then
			return ((cs.absLineArr :: { number })[bit32.rshift(pcAt - 1, cs.lineGap) + 1] or 0) + (lineArr[pcAt] or 0)
		end
		return 0
	end

	local function fillScratch(dst: DecodedInsn, p: number): DecodedInsn
		local cs = activeCs
		dst.pc, dst.op, dst.a, dst.b, dst.c, dst.d, dst.k, dst.uvMut =
			p, cs.insOp[p], cs.insA[p], cs.insB[p], cs.insC[p], cs.insD[p], cs.insK[p], cs.insUvMut[p]
		return dst
	end

	-- Compile a single instruction at `atPc` (returning Handler and its chain depth).
	local function compileSingle(atPc: number): (Handler, number)
		local cs = activeCs
		local ctx: ModuleContext, _proto: Proto, env: { [any]: any }, pdata: PredecodedProto? =
			cs.ctx, cs.proto, cs.env, cs.pdata
		local insOp: { [number]: number }, insA: { [number]: number }, insB: { [number]: number }, insC: { [number]: number }, insD: { [number]: number }, insK: { [number]: any }, insUvMut: { [number]: boolean? } =
			cs.insOp, cs.insA, cs.insB, cs.insC, cs.insD, cs.insK, cs.insUvMut
		local nextPcOf: { [number]: number }, enclosingLoop: { [number]: LoopSpan? }, compiledOps: { [number]: Handler }, chainDepth: { [number]: number } =
			cs.nextPcOf, cs.enclosingLoop, cs.compiledOps, cs.chainDepth
		local noTrampolineAt: { [number]: boolean }, fusedTail: { [number]: boolean }, loopByPrep: { [number]: LoopSpan }, loopByLatch: { [number]: LoopSpan }, staticCalleeAtCall: { [number]: any } =
			cs.noTrampolineAt, cs.fusedTail, cs.loopByPrep, cs.loopByLatch, cs.staticCallee
		local code: { number }, clen: number, kVals: { [number]: any }, kValues: { [number]: any }, childProtos: { number }, allProtos: { Proto } =
			cs.code, cs.clen, cs.kVals, cs.kValues, cs.childProtos, cs.allProtos
		local compiledEpoch: number, isCleanEnv: boolean, isPureCleanEnv: boolean, envExternallyImmutable: boolean =
			cs.compiledEpoch, cs.isCleanEnv, cs.isPureCleanEnv, cs.envExternallyImmutable
		local fastTableWrite: boolean, canFoldStatic: boolean, modInfo: DirectModuleInfo, mutMap: { [number]: { boolean } } =
			cs.fastTableWrite, cs.canFoldStatic, cs.modInfo, cs.mutMap
		local fixedRetKind: number, singleBoxedUpval: boolean, singleUnboxedUpval: boolean, singleDirectUpval: boolean, multiUnboxedCount: number =
			cs.fixedRetKind, cs.singleBoxedUpval, cs.singleUnboxedUpval, cs.singleDirectUpval, cs.multiUnboxedCount

		local op, a, b, c, d, k = insOp[atPc], insA[atPc], insB[atPc], insC[atPc], insD[atPc], insK[atPc]
		local nxt = nextPcOf[atPc]
		local enc = enclosingLoop[atPc]
		local nextIsLatch = enc ~= nil
			and (nxt == enc.latchPc or (insOp[nxt] == LOP_JUMP and nextPcOf[nxt] + insD[nxt] == enc.latchPc))

		local nextFn: Handler = if nextIsLatch then LATCH_RET else nil :: any
		local chainNext = false
		local patchNext = false
		if not nextIsLatch and nxt <= clen then
			local nf, ch, patch = resolveEdge(atPc, nxt, true)
			nextFn, chainNext, patchNext = nf, ch, patch
			if patch then
				linkLater(nxt, function(h: Handler)
					nextFn = h
				end)
			end
		end
		local nextDepth = if chainNext then (chainDepth[nxt] or 0) + 1 else 0
		local nextCont: Handler = if chainNext
			then nextFn
			elseif nextIsLatch then LATCH_HANDLER
			else function(_stack: Registers): Handler?
				return nextFn
			end

		-- Straight-line pure & table ops
		if op == LOP_NOP or op == LOP_BREAK or op == LOP_COVERAGE or op == LOP_PREPVARARGS then
			if chainNext then
				return nextFn, chainDepth[nxt] or 0
			end
			return function(_stack: Registers): Handler?
				return nextFn
			end, 0
		elseif op == LOP_LOADNIL then
			return function(stack: Registers): Handler?
				stack[a] = nil
				return nextCont(stack)
			end, nextDepth
		elseif op == LOP_LOADN then
			return function(stack: Registers): Handler?
				stack[a] = d
				return nextCont(stack)
			end, nextDepth
		elseif op == LOP_LOADK or op == LOP_LOADKX then
			return function(stack: Registers): Handler?
				stack[a] = k
				return nextCont(stack)
			end, nextDepth
		elseif op == LOP_LOADB then
			local bv = b ~= 0
			if c ~= 0 then
				local tgtPc = nxt + c
				local tFn, chT, patchT = resolveEdge(atPc, tgtPc, true)
				if patchT then
					linkLater(tgtPc, function(h: Handler)
						tFn = h
					end)
				end
				local tCont: Handler = if chT
					then tFn
					else function(_stack: Registers): Handler?
						return tFn
					end
				return function(stack: Registers): Handler?
					stack[a] = bv
					return tCont(stack)
				end,
					if chT then (chainDepth[tgtPc] or 0) + 1 else 0
			end
			return function(stack: Registers): Handler?
				stack[a] = bv
				return nextCont(stack)
			end, nextDepth
		elseif op == LOP_MOVE then
			if nextIsLatch then
				return function(stack: Registers): Handler?
					stack[a] = stack[b]
					return LATCH_RET
				end, 0
			end
			return function(stack: Registers): Handler?
				stack[a] = stack[b]
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_GETUPVAL then
			if insUvMut[atPc] then
				if singleBoxedUpval then
					return function(stack: Registers): Handler?
						local uv = stack[1]
						stack[a] = uv[1][uv[2]]
						return nextCont(stack)
					end,
						nextDepth
				end
				return function(stack: Registers): Handler?
					local uv = stack[1][b]
					stack[a] = uv[1][uv[2]]
					return nextCont(stack)
				end,
					nextDepth
			end
			if singleUnboxedUpval or multiUnboxedCount > 0 then
				local uSlot = if b == 0 then 1 else -b
				return function(stack: Registers): Handler?
					stack[a] = stack[uSlot]
					return nextCont(stack)
				end,
					nextDepth
			end
			return function(stack: Registers): Handler?
				stack[a] = stack[1][b]
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_SETUPVAL then
			if singleBoxedUpval then
				if nextIsLatch then
					return function(stack: Registers): Handler?
						local uv = stack[1]
						uv[1][uv[2]] = stack[a]
						return LATCH_RET
					end,
						0
				end
				return function(stack: Registers): Handler?
					local uv = stack[1]
					uv[1][uv[2]] = stack[a]
					return nextCont(stack)
				end,
					nextDepth
			end
			if nextIsLatch then
				return function(stack: Registers): Handler?
					local uv = stack[1][b]
					uv[1][uv[2]] = stack[a]
					return LATCH_RET
				end,
					0
			end
			return function(stack: Registers): Handler?
				local uv = stack[1][b]
				uv[1][uv[2]] = stack[a]
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_CLOSEUPVALS then
			return function(stack: Registers): Handler?
				local open: any = stack[4]
				if open ~= nil then
					if open[1] == stack then
						if open[2] >= a then
							open[3], open[1], open[2] = stack[open[2]], open, 3
							stack[4] = nil
						end
					else
						closeOpenUpvals(stack, a)
					end
				end
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_GETIMPORT then
			if k ~= nil then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = k
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			local iid = code[atPc + 1]
			local count, id0, id1, id2 = BytecodeCodec.decomposeImportId(iid)
			local k0 = kValues[id0 + 1]
			local k1 = if count >= 2 then kValues[id1 + 1] else nil
			local k2 = if count >= 3 then kValues[id2 + 1] else nil
			local cachedResolved = kVals[d]
			local cachedUnwrapped = if cachedResolved ~= nil then unwrapDirectImport(cachedResolved) else nil
			local function resolveImportSlow(stack: Registers)
				if envExternallyImmutable and cachedUnwrapped ~= nil and ctx.policyEpoch == compiledEpoch then
					stack[a] = cachedUnwrapped
					return
				end
				local r = env[k0]
				if count == 1 then
					stack[a] = if ctx.needsHostWrappers
						then RuntimeEnv.wrapExtractedValue(r, nil)
						else unwrapDirectImport(r)
					return
				end
				r = r[k1]
				if count == 2 then
					stack[a] = if ctx.needsHostWrappers
						then RuntimeEnv.wrapExtractedValue(r, nil)
						else unwrapDirectImport(r)
					return
				end
				r = r[k2]
				stack[a] = if ctx.needsHostWrappers
					then RuntimeEnv.wrapExtractedValue(r, nil)
					else unwrapDirectImport(r)
			end
			if count == 1 and k0 == "_G" and isCleanEnv then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = env._G
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			if
				isPureCleanEnv
				and cachedUnwrapped ~= nil
				and type(k0) == "string"
				and RuntimeEnv.SAFE_ROOT_VALUES[k0] ~= nil
				and bit32.btest(ctx.safeRootsMask, ROOT_BITS[k0] or 0)
			then
				local expectedRaw = rawget(env, k0)
				return regMeta(function(stack: Registers): Handler?
					if rawget(env, k0) == expectedRaw and ctx.policyEpoch == compiledEpoch then
						stack[a] = cachedUnwrapped
					else
						resolveImportSlow(stack)
					end
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			if count == 1 and isCleanEnv then
				return regMeta(function(stack: Registers): Handler?
					local v = env[k0]
					stack[a] = if v ~= nil then (DIRECT_UNWRAP[v] or v) else nil
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			return regMeta(function(stack: Registers): Handler?
				resolveImportSlow(stack)
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_GETGLOBAL then
			local key = k
			if isCleanEnv then
				return regMeta(function(stack: Registers): Handler?
					local v = env[key]
					local tv = type(v)
					stack[a] = if tv == "function" or tv == "table" then (DIRECT_UNWRAP[v] or v) else v
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			return regMeta(function(stack: Registers): Handler?
				local v = env[key]
				stack[a] = if ctx.needsHostWrappers
					then RuntimeEnv.wrapExtractedValue(v, nil)
					else unwrapDirectImport(v)
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_SETGLOBAL then
			local key = k
			local mayInv = SAFE_INVALIDATION_KEYS[key] ~= nil or (type(key) == "string" and ROOT_BITS[key] ~= nil)
			if isCleanEnv and not mayInv then
				if nextIsLatch then
					return regMeta(function(stack: Registers): Handler?
						env[key] = stack[a]
						return LATCH_RET
					end, atPc),
						0
				end
				return regMeta(function(stack: Registers): Handler?
					env[key] = stack[a]
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			return regMeta(function(stack: Registers): Handler?
				local v = stack[a]
				if mayInv then
					RuntimeEnv.invalidateEnvRoot(ctx, env, key)
				end
				if isHostTaintType(v) then
					cleanVmEnvs[env] = nil
					RuntimeEnv.markEnvNeedsHostWrappers(env)
				end
				env[key] = v
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_GETTABLE then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b][stack[c]]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_SETTABLE then
			if fastTableWrite then
				if nextIsLatch then
					return regMeta(function(stack: Registers): Handler?
						stack[b][stack[c]] = stack[a]
						return LATCH_RET
					end, atPc),
						0
				end
				return regMeta(function(stack: Registers): Handler?
					stack[b][stack[c]] = stack[a]
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			return regMeta(function(stack: Registers): Handler?
				local tbl, key, val = stack[b], stack[c], stack[a]
				if
					type(key) ~= "number"
					or (type(val) ~= "number" and type(val) ~= "string" and type(val) ~= "boolean" and val ~= nil)
				then
					if tbl == env or envContexts[tbl] ~= nil then
						RuntimeEnv.invalidateEnvRoot(ctx, tbl, key)
						if isHostTaintType(val) then
							RuntimeEnv.markEnvNeedsHostWrappers(tbl)
						end
					end
				end
				tbl[key] = val
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_GETTABLEKS then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b][k]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_SETTABLEKS then
			if fastTableWrite then
				if nextIsLatch then
					return regMeta(function(stack: Registers): Handler?
						stack[b][k] = stack[a]
						return LATCH_RET
					end, atPc),
						0
				end
				return regMeta(function(stack: Registers): Handler?
					stack[b][k] = stack[a]
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			local keyMayInv = SAFE_INVALIDATION_KEYS[k] ~= nil or (type(k) == "string" and ROOT_BITS[k] ~= nil)
			return regMeta(function(stack: Registers): Handler?
				local tbl, val = stack[b], stack[a]
				if
					keyMayInv
					or (type(val) ~= "number" and type(val) ~= "string" and type(val) ~= "boolean" and val ~= nil)
				then
					if tbl == env or envContexts[tbl] ~= nil then
						if keyMayInv then
							RuntimeEnv.invalidateEnvRoot(ctx, tbl, k)
						end
						if isHostTaintType(val) then
							RuntimeEnv.markEnvNeedsHostWrappers(tbl)
						end
					end
				end
				tbl[k] = val
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_GETTABLEN then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b][c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_SETTABLEN then
			if nextIsLatch then
				return regMeta(function(stack: Registers): Handler?
					stack[b][c] = stack[a]
					return LATCH_RET
				end, atPc),
					0
			end
			return regMeta(function(stack: Registers): Handler?
				stack[b][c] = stack[a]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_NAMECALL then
			local a1 = a + 1
			local strMethod = if type(k) == "string" then (string :: any)[k] else nil
			return regMeta(function(stack: Registers): Handler?
				local obj = stack[b]
				local m = if strMethod ~= nil and type(obj) == "string" then strMethod else obj[k]
				if m == nil then
					hostError("attempt to call missing method '" .. tostring(k) .. "' of " .. typeofFn(obj), 0)
				end
				stack[a1] = obj
				stack[a] = m
				return nextCont(stack)
			end, atPc),
				nextDepth
		-- Arithmetic & logic
		elseif op == LOP_ADD then
			if nextIsLatch then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] + stack[c]
					return LATCH_RET
				end, atPc),
					0
			end
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] + stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_SUB then
			if nextIsLatch then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] - stack[c]
					return LATCH_RET
				end, atPc),
					0
			end
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] - stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_MUL then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] * stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_DIV then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] / stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_MOD then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] % stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_POW then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] ^ stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_IDIV then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] // stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_ADDK then
			if nextIsLatch then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] + k
					return LATCH_RET
				end, atPc),
					0
			end
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] + k
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_SUBK then
			if nextIsLatch then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] - k
					return LATCH_RET
				end, atPc),
					0
			end
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] - k
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_MULK then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] * k
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_DIVK then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] / k
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_MODK then
			if nextIsLatch then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] % k
					return LATCH_RET
				end, atPc),
					0
			end
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] % k
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_POWK then
			if k == 0.5 then
				return regMeta(function(stack: Registers): Handler?
					local x = stack[b]
					stack[a] = if type(x) == "number" then (if x == 0 then 0 else math.sqrt(x)) else x ^ 0.5
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] ^ k
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_IDIVK then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = stack[b] // k
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_SUBRK then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = k - stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_DIVRK then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = k / stack[c]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_AND then
			return function(stack: Registers): Handler?
				local v = stack[b]
				stack[a] = if v then stack[c] else v
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_OR then
			return function(stack: Registers): Handler?
				local v = stack[b]
				stack[a] = if v then v else stack[c]
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_ANDK then
			return function(stack: Registers): Handler?
				local v = stack[b]
				stack[a] = if v then k else v
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_ORK then
			return function(stack: Registers): Handler?
				local v = stack[b]
				stack[a] = if v then v else k
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_NOT then
			return function(stack: Registers): Handler?
				stack[a] = not stack[b]
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_MINUS then
			if nextIsLatch then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = -stack[b]
					return LATCH_RET
				end, atPc),
					0
			end
			return regMeta(function(stack: Registers): Handler?
				stack[a] = -stack[b]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_LENGTH then
			return regMeta(function(stack: Registers): Handler?
				stack[a] = #stack[b]
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_CONCAT then
			local count = c - b + 1
			if count == 2 then
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] .. stack[c]
					return nextCont(stack)
				end, atPc),
					nextDepth
			elseif count == 3 then
				local b1 = b + 1
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] .. stack[b1] .. stack[c]
					return nextCont(stack)
				end, atPc),
					nextDepth
			elseif count == 4 then
				local b1, b2 = b + 1, b + 2
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] .. stack[b1] .. stack[b2] .. stack[c]
					return nextCont(stack)
				end, atPc),
					nextDepth
			elseif count == 5 then
				local b1, b2, b3 = b + 1, b + 2, b + 3
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] .. stack[b1] .. stack[b2] .. stack[b3] .. stack[c]
					return nextCont(stack)
				end, atPc),
					nextDepth
			elseif count == 6 then
				local b1, b2, b3, b4 = b + 1, b + 2, b + 3, b + 4
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] .. stack[b1] .. stack[b2] .. stack[b3] .. stack[b4] .. stack[c]
					return nextCont(stack)
				end, atPc),
					nextDepth
			elseif count == 7 then
				local b1, b2, b3, b4, b5 = b + 1, b + 2, b + 3, b + 4, b + 5
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b] .. stack[b1] .. stack[b2] .. stack[b3] .. stack[b4] .. stack[b5] .. stack[c]
					return nextCont(stack)
				end, atPc),
					nextDepth
			elseif count == 8 then
				local b1, b2, b3, b4, b5, b6 = b + 1, b + 2, b + 3, b + 4, b + 5, b + 6
				return regMeta(function(stack: Registers): Handler?
					stack[a] = stack[b]
						.. stack[b1]
						.. stack[b2]
						.. stack[b3]
						.. stack[b4]
						.. stack[b5]
						.. stack[b6]
						.. stack[c]
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			return regMeta(function(stack: Registers): Handler?
				local acc = stack[c]
				for idx = c - 1, b, -1 do
					acc = stack[idx] .. acc
				end
				stack[a] = acc
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_NEWTABLE then
			local arrCap = if d > 65536 then 65536 else d
			if arrCap > 0 then
				return function(stack: Registers): Handler?
					stack[a] = table.create(arrCap)
					return nextCont(stack)
				end,
					nextDepth
			elseif b > 0 then
				local hashSize = bit32.lshift(1, b - 1)
				local cloneSeed = Verifier.cloneDuptableSeed
				return function(stack: Registers): Handler?
					stack[a] = cloneSeed(hashSize)
					return nextCont(stack)
				end,
					nextDepth
			end
			return function(stack: Registers): Handler?
				stack[a] = {}
				return nextCont(stack)
			end, nextDepth
		elseif op == LOP_DUPTABLE then
			local tmpl = k
			return function(stack: Registers): Handler?
				stack[a] = table.clone(tmpl)
				return nextCont(stack)
			end,
				nextDepth
		elseif op == LOP_SETLIST then
			local count = c - 1
			local idx0 = d
			if count >= 0 then
				return regMeta(function(stack: Registers): Handler?
					local tbl = stack[a]
					for i = 0, count - 1 do
						tbl[idx0 + i] = stack[b + i]
					end
					return nextCont(stack)
				end, atPc),
					nextDepth
			end
			return regMeta(function(stack: Registers): Handler?
				local tbl = stack[a]
				local top = (stack[5] :: number) - 1
				if top >= b then
					table.move(stack, b, top, idx0, tbl)
				end
				return nextCont(stack)
			end, atPc),
				nextDepth
		elseif op == LOP_GETVARARGS then
			if b == 0 then
				return function(stack: Registers): Handler?
					local nv = stack[3] :: number
					if nv > 0 then
						table.move(stack[2] :: { any }, 1, nv, a, stack)
					end
					stack[5] = a + nv
					return nextCont(stack)
				end,
					nextDepth
			end
			local count = b - 1
			return function(stack: Registers): Handler?
				local nv = stack[3] :: number
				local va = stack[2] :: { any }
				for i = 1, count do
					stack[a + i - 1] = if i <= nv then va[i] else nil
				end
				return nextCont(stack)
			end,
				nextDepth
		-- Closures
		elseif op == LOP_NEWCLOSURE or op == LOP_DUPCLOSURE then
			local childProto: Proto
			if op == LOP_NEWCLOSURE then
				childProto = allProtos[childProtos[d + 1] + 1]
			else
				childProto = allProtos[kValues[d + 1] + 1]
			end
			local nups = childProto.nups
			local childMut = mutMap[childProto.id + 1]
			-- Consume following LOP_CAPTURE instructions.
			local capTypes: { number } = table.create(nups) :: any
			local capSlots: { number } = table.create(nups) :: any
			local capIsBoxed: { boolean } = table.create(nups) :: any
			local afterCapPc = nxt
			for u = 1, nups do
				local capInsn = code[afterCapPc]
				local ct = bit32.band(bit32.rshift(capInsn, 8), 0xff)
				local cb = bit32.band(bit32.rshift(capInsn, 16), 0xff)
				capTypes[u] = ct
				capSlots[u] = if ct == LCT_VAL or ct == LCT_REF then cb + REG_OFFSET else cb + 1
				capIsBoxed[u] = childMut == nil or childMut[u]
				afterCapPc += 1
			end
			local afterIsLatch = enc ~= nil and afterCapPc == enc.latchPc
			local afterFn: Handler = nil :: any
			local chainAfter = false
			if not afterIsLatch and afterCapPc <= clen then
				local af, chA, patchA = resolveEdge(atPc, afterCapPc, true)
				afterFn, chainAfter = af, chA
				if patchA then
					linkLater(afterCapPc, function(h: Handler)
						afterFn = h
					end)
				end
			end

			local afterCont: Handler = if chainAfter
				then afterFn
				elseif afterIsLatch then LATCH_HANDLER
				else function(_stack: Registers): Handler?
					return afterFn
				end
			if chainAfter or afterIsLatch then
				noTrampolineAt[atPc] = true
			end

			local cachedChildMaker: ((...any) -> (...any) -> ...any)? = nil
			local cachedChildEpoch = -1
			local function getChildMaker(): (...any) -> (...any) -> ...any
				local cm = cachedChildMaker
				if cm ~= nil and (canFoldStatic or cachedChildEpoch == ctx.policyEpoch) then
					return cm
				end
				local cc = getDirectProto(ctx, childProto, env)
				cachedChildMaker = cc.makeClosure
				cachedChildEpoch = cc.epoch
				return cc.makeClosure
			end

			if nups == 0 then
				if op == LOP_DUPCLOSURE then
					local cachedFn: ((...any) -> ...any)? = nil
					local childId = childProto.id
					return regMeta(function(stack: Registers): Handler?
						local fn = cachedFn
						if fn == nil then
							local cache = ctx.dupClosureCache
							if cache == nil then
								cache = {}
								ctx.dupClosureCache = cache
							end
							local c: { [number]: (...any) -> ...any } = cache :: any
							fn = c[childId]
							if fn == nil then
								local created = getChildMaker()(EMPTY_UPVALS)
								c[childId] = created
								fn = created
							end
							cachedFn = fn
						end
						stack[a] = fn
						return afterCont(stack)
					end, atPc),
						if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
				end
				return regMeta(function(stack: Registers): Handler?
					stack[a] = getChildMaker()(EMPTY_UPVALS)
					return afterCont(stack)
				end, atPc),
					if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
			end

			local function eqUpvalVal(x: any, y: any): boolean
				if not hostRawequal(x, y) then
					return false
				end
				if x == 0 and type(x) == "number" then
					return (1 / (x :: number)) == (1 / (y :: number))
				end
				return true
			end

			-- Specialized 1-upval capture fast path (including DUPCLOSURE cache and self-capture reuse).
			if nups == 1 then
				local ct1, cs1, box1 = capTypes[1], capSlots[1], capIsBoxed[1]
				local childSingleBoxed = box1 == true
				local childSingleUnboxed = not childSingleBoxed and not modInfo.selfCapturedProtos[childProto.id]
				local childSingleDirect = childSingleBoxed or childSingleUnboxed
				local selfCap1 = ct1 == LCT_VAL and cs1 == a
				if op == LOP_DUPCLOSURE then
					if selfCap1 then
						return regMeta(function(stack: Registers): Handler?
							local cache = ctx.dupClosureCache
							if cache ~= nil then
								local prev = cache[childProto.id]
								if prev ~= nil then
									local pm = getClosureMeta(prev)
									if pm ~= nil and pm.env == env and pm.upvals[1] == prev then
										stack[a] = prev
										return afterCont(stack)
									end
								end
							else
								cache = {}
								ctx.dupClosureCache = cache
							end
							local uvs: any = if childSingleBoxed then { nil :: any, 1 } else { nil }
							local fn = getChildMaker()(uvs)
							stack[a] = fn
							if childSingleBoxed then
								uvs[1] = { fn }
							else
								uvs[1] = fn
							end
							local c: { [number]: (...any) -> ...any } = cache :: any
							c[childProto.id] = fn
							return afterCont(stack)
						end, atPc),
							if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
					end
					local cachedPrev: ((...any) -> ...any)? = nil
					local cachedUv1: any = nil
					local cachedRef: any = nil
					local childId = childProto.id
					return regMeta(function(stack: Registers): Handler?
						local uv1: any
						if ct1 == LCT_VAL then
							uv1 = if box1 then { { stack[cs1] } :: any, 1 } :: any else stack[cs1]
						elseif ct1 == LCT_REF then
							uv1 = captureOpenUpval(stack, cs1)
						else
							uv1 = if singleDirectUpval
								then stack[1]
								elseif multiUnboxedCount > 0 then stack[cs1]
								else stack[1][cs1]
						end
						local cache = ctx.dupClosureCache
						if cachedPrev ~= nil and cache == cachedRef and eqUpvalVal(cachedUv1, uv1) then
							stack[a] = cachedPrev
							return afterCont(stack)
						end
						if cache ~= nil then
							local prev = cache[childId]
							if prev ~= nil then
								local pm = getClosureMeta(prev)
								if pm ~= nil and pm.env == env and eqUpvalVal(pm.upvals[1], uv1) then
									cachedPrev, cachedUv1, cachedRef = prev, uv1, cache
									stack[a] = prev
									return afterCont(stack)
								end
							end
						else
							cache = {}
							ctx.dupClosureCache = cache
						end
						local fn = getChildMaker()(if childSingleDirect then uv1 else { uv1 })
						local c: { [number]: (...any) -> ...any } = cache :: any
						c[childId] = fn
						cachedPrev, cachedUv1, cachedRef = fn, uv1, cache
						stack[a] = fn
						return afterCont(stack)
					end, atPc),
						if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
				end
				if not selfCap1 then
					if ct1 == LCT_REF then
						if childSingleBoxed then
							return regMeta(function(stack: Registers): Handler?
								local open: any = stack[4]
								local uv: any
								if open == nil then
									uv = { stack :: any, cs1, false }
									stack[4] = uv
									if resumingDirectCoroutineDepth > 0 then
										local co = coRunning()
										local openSet = openStacksByThread[co]
										if openSet == nil then
											openSet = setmetatable({}, { __mode = "k" }) :: any
											openStacksByThread[co] = openSet
										end
										(openSet :: { [Registers]: boolean })[stack] = true
									end
								elseif open[1] == stack and open[2] == cs1 then
									uv = open
								else
									uv = captureOpenUpval(stack, cs1)
								end
								local cm = cachedChildMaker
								if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
									cm = getChildMaker()
								end
								stack[a] = (cm :: any)(uv)
								return afterCont(stack)
							end, atPc),
								if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
						end
					elseif ct1 == LCT_VAL and not box1 then
						local isTailClos1 = fixedRetKind == 1
							and insOp[afterCapPc] == LOP_RETURN
							and insA[afterCapPc] == a
						if isTailClos1 and childSingleUnboxed then
							noTrampolineAt[atPc] = true
							return function(stack: Registers): Handler?
								local cm = cachedChildMaker
								if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
									cm = getChildMaker()
								end
								stack[1] = (cm :: any)(stack[cs1])
								return nil
							end,
								0
						end
						if childSingleUnboxed then
							return function(stack: Registers): Handler?
								local cm = cachedChildMaker
								if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
									cm = getChildMaker()
								end
								stack[a] = (cm :: any)(stack[cs1])
								return afterCont(stack)
							end,
								if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
						end
						return function(stack: Registers): Handler?
							local cm = cachedChildMaker
							if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
								cm = getChildMaker()
							end
							stack[a] = (cm :: any)({ stack[cs1] })
							return afterCont(stack)
						end,
							if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
					elseif ct1 ~= LCT_VAL then
						-- LCT_UPVAL
						return regMeta(function(stack: Registers): Handler?
							local cm = cachedChildMaker
							if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
								cm = getChildMaker()
							end
							local uv = if singleDirectUpval
								then stack[1]
								elseif multiUnboxedCount > 0 then stack[cs1]
								else stack[1][cs1]
							stack[a] = (cm :: any)(if childSingleDirect then uv else { uv })
							return afterCont(stack)
						end, atPc),
							if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
					end
				end
				return regMeta(function(stack: Registers): Handler?
					local uvs: any = if childSingleBoxed then { nil :: any, 1 } else { nil }
					local fn = getChildMaker()(uvs)
					stack[a] = fn
					local v: any
					if ct1 == LCT_VAL then
						v = if box1 then { { stack[cs1] } :: any, 1 } :: any else stack[cs1]
					elseif ct1 == LCT_REF then
						v = captureOpenUpval(stack, cs1)
					else
						v = if singleDirectUpval
							then stack[1]
							elseif multiUnboxedCount > 0 then stack[cs1]
							else stack[1][cs1]
					end
					if childSingleBoxed then
						uvs[1], uvs[2] = v[1], v[2]
					else
						uvs[1] = v
					end
					return afterCont(stack)
				end, atPc),
					if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
			end

			-- Specialized 2-upval and 3-upval non-DUPCLOSURE fast paths (zero table allocation when all LCT_VAL immutable!).
			if (nups == 2 or nups == 3) and op == LOP_NEWCLOSURE then
				local ct1, cs1, box1 = capTypes[1], capSlots[1], capIsBoxed[1]
				local ct2, cs2, box2 = capTypes[2], capSlots[2], capIsBoxed[2]
				local ct3, cs3 = capTypes[3] or 0, capSlots[3] or 0
				local selfCapM = (ct1 == LCT_VAL and cs1 == a)
					or (ct2 == LCT_VAL and cs2 == a)
					or (nups == 3 and ct3 == LCT_VAL and cs3 == a)
				if not selfCapM then
					local childMultiUnboxed = not childProto.isvararg
						and childMut ~= nil
						and not modInfo.selfCapturedProtos[childProto.id]
						and not childMut[1]
						and not childMut[2]
						and (nups == 2 or not childMut[3])
					local v1IsVal, v1IsRef = ct1 == LCT_VAL, ct1 == LCT_REF
					local v2IsVal, v2IsRef = ct2 == LCT_VAL, ct2 == LCT_REF
					if childMultiUnboxed then
						if nups == 2 then
							local slot1 = if v1IsVal
								then cs1
								elseif singleDirectUpval then 1
								elseif multiUnboxedCount > 0 then cs1
								else 0
							local slot2 = if v2IsVal
								then cs2
								elseif singleDirectUpval then 1
								elseif multiUnboxedCount > 0 then cs2
								else 0
							if slot1 > 0 and slot2 > 0 then
								local isTailClos2 = fixedRetKind == 1
									and insOp[afterCapPc] == LOP_RETURN
									and insA[afterCapPc] == a
								if isTailClos2 then
									noTrampolineAt[atPc] = true
									return function(stack: Registers): Handler?
										local cm = cachedChildMaker
										if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
											cm = getChildMaker()
										end
										stack[1] = (cm :: any)(stack[slot1], stack[slot2])
										return nil
									end,
										0
								end
								return function(stack: Registers): Handler?
									local cm = cachedChildMaker
									if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
										cm = getChildMaker()
									end
									stack[a] = (cm :: any)(stack[slot1], stack[slot2])
									return afterCont(stack)
								end,
									if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
							end
							return function(stack: Registers): Handler?
								local cm = cachedChildMaker
								if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
									cm = getChildMaker()
								end
								local u1: any = if slot1 > 0 then stack[slot1] else stack[1][cs1]
								local u2: any = if slot2 > 0 then stack[slot2] else stack[1][cs2]
								stack[a] = (cm :: any)(u1, u2)
								return afterCont(stack)
							end,
								if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
						else
							local v3IsVal = ct3 == LCT_VAL
							return regMeta(function(stack: Registers): Handler?
								local cm = cachedChildMaker
								if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
									cm = getChildMaker()
								end
								local u1: any = if v1IsVal
									then stack[cs1]
									elseif singleDirectUpval then stack[1]
									elseif multiUnboxedCount > 0 then stack[cs1]
									else stack[1][cs1]
								local u2: any = if v2IsVal
									then stack[cs2]
									elseif singleDirectUpval then stack[1]
									elseif multiUnboxedCount > 0 then stack[cs2]
									else stack[1][cs2]
								local u3: any = if v3IsVal
									then stack[cs3]
									elseif singleDirectUpval then stack[1]
									elseif multiUnboxedCount > 0 then stack[cs3]
									else stack[1][cs3]
								stack[a] = (cm :: any)(u1, u2, u3)
								return afterCont(stack)
							end, atPc),
								if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
						end
					elseif nups == 2 then
						return regMeta(function(stack: Registers): Handler?
							local cm = cachedChildMaker
							if cm == nil or (not canFoldStatic and cachedChildEpoch ~= ctx.policyEpoch) then
								cm = getChildMaker()
							end
							local u1: any = if v1IsRef
								then captureOpenUpval(stack, cs1)
								elseif v1IsVal then (if box1
									then { { stack[cs1] } :: any, 1 } :: any
									else stack[cs1])
								elseif singleDirectUpval then stack[1]
								elseif multiUnboxedCount > 0 then stack[cs1]
								else stack[1][cs1]
							local u2: any = if v2IsRef
								then captureOpenUpval(stack, cs2)
								elseif v2IsVal then (if box2
									then { { stack[cs2] } :: any, 1 } :: any
									else stack[cs2])
								elseif singleDirectUpval then stack[1]
								elseif multiUnboxedCount > 0 then stack[cs2]
								else stack[1][cs2]
							stack[a] = (cm :: any)({ u1, u2 })
							return afterCont(stack)
						end, atPc),
							if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
					end
				end
			end

			local hasSelfCap = false
			for u = 1, nups do
				if capTypes[u] == LCT_VAL and capSlots[u] == a then
					hasSelfCap = true
					break
				end
			end
			local childMultiUnboxedGen = not childProto.isvararg
				and (nups == 2 or nups == 3)
				and childMut ~= nil
				and not modInfo.selfCapturedProtos[childProto.id]
				and not childMut[1]
				and not childMut[2]
				and (nups == 2 or not childMut[3])
			local isDup = op == LOP_DUPCLOSURE and not hasSelfCap
			return regMeta(function(stack: Registers): Handler?
				local parentUvs = stack[1]
				if isDup then
					local uvs = table.create(nups)
					for u = 1, nups do
						local ct = capTypes[u]
						local cs = capSlots[u]
						if ct == LCT_VAL then
							uvs[u] = if capIsBoxed[u] then { { stack[cs] } :: any, 1 } :: any else stack[cs]
						elseif ct == LCT_REF then
							uvs[u] = captureOpenUpval(stack, cs)
						else
							uvs[u] = if singleDirectUpval
								then parentUvs
								elseif multiUnboxedCount > 0 then stack[cs]
								else parentUvs[cs]
						end
					end
					local cache = ctx.dupClosureCache
					if cache ~= nil then
						local prev = cache[childProto.id]
						if prev ~= nil then
							local pm = getClosureMeta(prev)
							if pm ~= nil and pm.env == env then
								local same = true
								for u = 1, nups do
									if not eqUpvalVal(pm.upvals[u], uvs[u]) then
										same = false
										break
									end
								end
								if same then
									stack[a] = prev
									return afterCont(stack)
								end
							end
						end
					else
						cache = {}
						ctx.dupClosureCache = cache
					end
					local fn = if childMultiUnboxedGen
						then (if nups == 2
							then getChildMaker()(uvs[1], uvs[2])
							else getChildMaker()(uvs[1], uvs[2], uvs[3]))
						else getChildMaker()(uvs)
					local c: { [number]: (...any) -> ...any } = cache :: any
					c[childProto.id] = fn
					stack[a] = fn
					return afterCont(stack)
				end
				-- Standard NEWCLOSURE / self-capturing DUPCLOSURE: write stack[a] = fn BEFORE capturing!
				local uvs = table.create(nups)
				local fn = getChildMaker()(uvs)
				stack[a] = fn
				for u = 1, nups do
					local ct = capTypes[u]
					local cs = capSlots[u]
					if ct == LCT_VAL then
						uvs[u] = if capIsBoxed[u] then { { stack[cs] } :: any, 1 } :: any else stack[cs]
					elseif ct == LCT_REF then
						uvs[u] = captureOpenUpval(stack, cs)
					else
						uvs[u] = if singleDirectUpval
							then parentUvs
							elseif multiUnboxedCount > 0 then stack[cs]
							else parentUvs[cs]
					end
				end
				return afterCont(stack)
			end, atPc),
				if chainAfter then (chainDepth[afterCapPc] or 0) + 1 else 0
		elseif op == LOP_CAPTURE then
			-- Consumed by NEWCLOSURE / DUPCLOSURE.
			return regMeta(function(_stack: Registers): Handler?
				return nextFn
			end, atPc), 0
		-- Calls (chain forward edges bounded by CHAIN_LIMIT + shouldDeepDeopt host-stack guard)
		elseif op == LOP_CALL or op == LOP_CALLFB then
			local nargs = b - 1 -- -1 means multret args
			local nrets = c - 1 -- -1 means multret results
			local a1, a2, a3 = a + 1, a + 2, a + 3
			local callCont: Handler = if chainNext
				then nextFn
				elseif nextIsLatch then LATCH_HANDLER
				else function(_stack: Registers): Handler?
					return nextFn
				end
			local callDepth = if chainNext then nextDepth else 0
			if chainNext or nextIsLatch then
				noTrampolineAt[atPc] = true
			end
			local staticCallee = staticCalleeAtCall[atPc]
			if staticCallee ~= nil then
				if staticCallee == directPcall and nrets >= 1 and nrets <= 4 and nargs >= 1 and nargs <= 3 then
					if nrets == 2 then
						return regMeta(DirectCallFast.pcall(a, nargs - 1, callCont, nil, nil, nil, nil, nil), atPc),
							callDepth
					end
					return regMeta(DirectCallFast.pcallN(a, nargs - 1, nrets, callCont, nil, nil, nil, nil, nil), atPc),
						callDepth
				elseif staticCallee == directXpcall and nrets == 2 and nargs >= 2 and nargs <= 3 then
					return regMeta(DirectCallFast.xpcall(a, nargs, callCont), atPc), callDepth
				elseif staticCallee == DirectCallFast.dcResume and nrets == 2 and nargs >= 1 and nargs <= 2 then
					return regMeta(DirectCallFast.resume(a, nargs, callCont), atPc), callDepth
				elseif staticCallee == DirectCallFast.dcYield and nargs == 1 and (nrets == 0 or nrets == 1) then
					return regMeta(DirectCallFast.yield(a, nrets, callCont, nextIsLatch), atPc), callDepth
				elseif staticCallee == DirectCallFast.dcCreate and nargs == 1 and nrets == 1 then
					return regMeta(DirectCallFast.create(a, callCont), atPc), callDepth
				elseif
					DirectCallFast.isPureHostC(staticCallee)
					and nargs >= 0
					and nargs <= 4
					and nrets >= 0
					and nrets <= 3
				then
					local isTailRet1 = nrets == 1 and fixedRetKind == 1 and insOp[nxt] == LOP_RETURN and insA[nxt] == a
					local hC = DirectCallFast.hostC(staticCallee, a, nargs, nrets, callCont, nextIsLatch, isTailRet1)
					if hC ~= nil then
						if isTailRet1 or ((nrets == 1 or nrets == 0) and nextIsLatch) then
							noTrampolineAt[atPc] = true
							return regMeta(hC, atPc), 0
						end
						return regMeta(hC, atPc), callDepth
					end
				end
			end

			if nrets == 1 then
				local isTailRet1 = fixedRetKind == 1 and insOp[nxt] == LOP_RETURN and insA[nxt] == a
				if isTailRet1 or nextIsLatch then
					noTrampolineAt[atPc] = true
					local dstSlot = if isTailRet1 then 1 else a
					local retVal: Handler? = if isTailRet1 then nil else LATCH_RET
					if nargs == 0 then
						return regMeta(function(stack: Registers): Handler?
							local r1 = stack[a]()
							stack[dstSlot] = if r1 == MULTRET_BRIDGE
								then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
								else r1
							return retVal
						end, atPc),
							0
					elseif nargs == 1 then
						return regMeta(function(stack: Registers): Handler?
							local r1 = stack[a](stack[a1])
							stack[dstSlot] = if r1 == MULTRET_BRIDGE
								then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
								else r1
							return retVal
						end, atPc),
							0
					elseif nargs == 2 then
						return regMeta(function(stack: Registers): Handler?
							local r1 = stack[a](stack[a1], stack[a2])
							stack[dstSlot] = if r1 == MULTRET_BRIDGE
								then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
								else r1
							return retVal
						end, atPc),
							0
					elseif nargs == 3 then
						return regMeta(function(stack: Registers): Handler?
							local r1 = stack[a](stack[a1], stack[a2], stack[a3])
							stack[dstSlot] = if r1 == MULTRET_BRIDGE
								then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
								else r1
							return retVal
						end, atPc),
							0
					elseif nargs >= 4 then
						local lastArg = a + nargs
						return regMeta(function(stack: Registers): Handler?
							local r1 = stack[a](hostUnpack(stack, a1, lastArg))
							stack[dstSlot] = if r1 == MULTRET_BRIDGE
								then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
								else r1
							return retVal
						end, atPc),
							0
					else
						return regMeta(function(stack: Registers): Handler?
							local top = (stack[5] :: number) - 1
							local r1 = if top >= a1 then stack[a](hostUnpack(stack, a1, top)) else stack[a]()
							stack[dstSlot] = if r1 == MULTRET_BRIDGE
								then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
								else r1
							return retVal
						end, atPc),
							0
					end
				end
				if nargs == 0 then
					return regMeta(function(stack: Registers): Handler?
						local r1 = stack[a]()
						stack[a] = if r1 == MULTRET_BRIDGE
							then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							else r1
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 1 then
					return regMeta(function(stack: Registers): Handler?
						local r1 = stack[a](stack[a1])
						stack[a] = if r1 == MULTRET_BRIDGE
							then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							else r1
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 2 then
					return regMeta(function(stack: Registers): Handler?
						local r1 = stack[a](stack[a1], stack[a2])
						stack[a] = if r1 == MULTRET_BRIDGE
							then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							else r1
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 3 then
					return regMeta(function(stack: Registers): Handler?
						local r1 = stack[a](stack[a1], stack[a2], stack[a3])
						stack[a] = if r1 == MULTRET_BRIDGE
							then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							else r1
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 4 then
					local a4 = a + 4
					return regMeta(function(stack: Registers): Handler?
						local r1 = stack[a](stack[a1], stack[a2], stack[a3], stack[a4])
						stack[a] = if r1 == MULTRET_BRIDGE
							then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							else r1
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs >= 5 then
					local lastArg = a + nargs
					return regMeta(function(stack: Registers): Handler?
						local r1 = stack[a](hostUnpack(stack, a1, lastArg))
						stack[a] = if r1 == MULTRET_BRIDGE
							then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							else r1
						return callCont(stack)
					end, atPc),
						callDepth
				else
					return regMeta(function(stack: Registers): Handler?
						local top = (stack[5] :: number) - 1
						local r1 = if top >= a1 then stack[a](hostUnpack(stack, a1, top)) else stack[a]()
						stack[a] = if r1 == MULTRET_BRIDGE
							then (bridgeRef[1] :: { any })[bridgeRef[2] :: number]
							else r1
						return callCont(stack)
					end, atPc),
						callDepth
				end
			elseif nrets == 0 then
				if nargs == 0 then
					return regMeta(function(stack: Registers): Handler?
						stack[a]()
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 1 then
					return regMeta(function(stack: Registers): Handler?
						stack[a](stack[a1])
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 2 then
					return regMeta(function(stack: Registers): Handler?
						stack[a](stack[a1], stack[a2])
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 3 then
					return regMeta(function(stack: Registers): Handler?
						stack[a](stack[a1], stack[a2], stack[a3])
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs >= 4 then
					local lastArg = a + nargs
					return regMeta(function(stack: Registers): Handler?
						stack[a](hostUnpack(stack, a1, lastArg))
						return callCont(stack)
					end, atPc),
						callDepth
				else
					return regMeta(function(stack: Registers): Handler?
						local top = (stack[5] :: number) - 1
						if top >= a1 then
							stack[a](hostUnpack(stack, a1, top))
						else
							stack[a]()
						end
						return callCont(stack)
					end, atPc),
						callDepth
				end
			elseif nrets == 2 then
				if nargs == 0 then
					return regMeta(function(stack: Registers): Handler?
						local r1, r2 = stack[a]()
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1] = r1, r2
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1] = bBuf[bOff], bBuf[bOff + 1]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 1 then
					return regMeta(function(stack: Registers): Handler?
						local r1, r2 = stack[a](stack[a1])
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1] = r1, r2
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1] = bBuf[bOff], bBuf[bOff + 1]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 2 then
					return regMeta(function(stack: Registers): Handler?
						local r1, r2 = stack[a](stack[a1], stack[a2])
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1] = r1, r2
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1] = bBuf[bOff], bBuf[bOff + 1]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 3 then
					return regMeta(function(stack: Registers): Handler?
						local r1, r2 = stack[a](stack[a1], stack[a2], stack[a3])
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1] = r1, r2
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1] = bBuf[bOff], bBuf[bOff + 1]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 4 then
					local a4 = a + 4
					return regMeta(function(stack: Registers): Handler?
						local r1, r2 = stack[a](stack[a1], stack[a2], stack[a3], stack[a4])
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1] = r1, r2
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1] = bBuf[bOff], bBuf[bOff + 1]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs >= 5 then
					local lastArg = a + nargs
					return regMeta(function(stack: Registers): Handler?
						local r1, r2 = stack[a](hostUnpack(stack, a1, lastArg))
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1] = r1, r2
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1] = bBuf[bOff], bBuf[bOff + 1]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				else
					return regMeta(function(stack: Registers): Handler?
						local top = (stack[5] :: number) - 1
						local r1, r2
						if top >= a1 then
							r1, r2 = stack[a](hostUnpack(stack, a1, top))
						else
							r1, r2 = stack[a]()
						end
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1] = r1, r2
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1] = bBuf[bOff], bBuf[bOff + 1]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				end
			elseif nrets == 3 and nargs >= 0 and nargs <= 3 then
				if nargs == 0 then
					return regMeta(function(stack: Registers): Handler?
						local r1, r2, r3 = stack[a]()
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1], stack[a2] = r1, r2, r3
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1], stack[a2] = bBuf[bOff], bBuf[bOff + 1], bBuf[bOff + 2]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 1 then
					return regMeta(function(stack: Registers): Handler?
						local r1, r2, r3 = stack[a](stack[a1])
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1], stack[a2] = r1, r2, r3
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1], stack[a2] = bBuf[bOff], bBuf[bOff + 1], bBuf[bOff + 2]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 2 then
					return regMeta(function(stack: Registers): Handler?
						local r1, r2, r3 = stack[a](stack[a1], stack[a2])
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1], stack[a2] = r1, r2, r3
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1], stack[a2] = bBuf[bOff], bBuf[bOff + 1], bBuf[bOff + 2]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				else
					return regMeta(function(stack: Registers): Handler?
						local r1, r2, r3 = stack[a](stack[a1], stack[a2], stack[a3])
						if r1 ~= MULTRET_BRIDGE then
							stack[a], stack[a1], stack[a2] = r1, r2, r3
						else
							local bBuf, bOff = bridgeRef[1] :: { any }, bridgeRef[2] :: number
							stack[a], stack[a1], stack[a2] = bBuf[bOff], bBuf[bOff + 1], bBuf[bOff + 2]
						end
						return callCont(stack)
					end, atPc),
						callDepth
				end
			elseif nrets > 0 then
				if nargs >= 0 then
					local lastArg = a + nargs
					return regMeta(function(stack: Registers): Handler?
						if nargs == 0 then
							storeFixedRets(stack, a, nrets, stack[a]())
						else
							storeFixedRets(stack, a, nrets, stack[a](hostUnpack(stack, a1, lastArg)))
						end
						return callCont(stack)
					end, atPc),
						callDepth
				end
				return regMeta(function(stack: Registers): Handler?
					local top = (stack[5] :: number) - 1
					if top >= a1 then
						storeFixedRets(stack, a, nrets, stack[a](hostUnpack(stack, a1, top)))
					else
						storeFixedRets(stack, a, nrets, stack[a]())
					end
					return callCont(stack)
				end, atPc),
					callDepth
			else
				-- Multret results (c == 0)
				local isTailMultret = insOp[nxt] == LOP_RETURN and insA[nxt] == a and insB[nxt] == 0
				if isTailMultret then
					noTrampolineAt[atPc] = true
					local storeTail = DirectProtoHelpers.storeTailMultret
					if nargs == 0 then
						return regMeta(function(stack: Registers): Handler?
							storeTail(stack, a, stack[a]())
							return nil
						end, atPc),
							0
					elseif nargs == 1 then
						return regMeta(function(stack: Registers): Handler?
							storeTail(stack, a, stack[a](stack[a1]))
							return nil
						end, atPc),
							0
					elseif nargs == 2 then
						return regMeta(function(stack: Registers): Handler?
							storeTail(stack, a, stack[a](stack[a1], stack[a2]))
							return nil
						end, atPc),
							0
					elseif nargs == 3 then
						return regMeta(function(stack: Registers): Handler?
							storeTail(stack, a, stack[a](stack[a1], stack[a2], stack[a3]))
							return nil
						end, atPc),
							0
					elseif nargs > 3 then
						local lastArg = a + nargs
						return regMeta(function(stack: Registers): Handler?
							storeTail(stack, a, stack[a](hostUnpack(stack, a1, lastArg)))
							return nil
						end, atPc),
							0
					end
					local a4 = a + 4
					return regMeta(function(stack: Registers): Handler?
						local top = (stack[5] :: number) - 1
						local n = top - a1
						if n == 0 then
							storeTail(stack, a, stack[a](stack[a1]))
						elseif n == 1 then
							storeTail(stack, a, stack[a](stack[a1], stack[a2]))
						elseif n == 2 then
							storeTail(stack, a, stack[a](stack[a1], stack[a2], stack[a3]))
						elseif n == 3 then
							storeTail(stack, a, stack[a](stack[a1], stack[a2], stack[a3], stack[a4]))
						elseif n > 3 then
							storeTail(stack, a, stack[a](hostUnpack(stack, a1, top)))
						else
							storeTail(stack, a, stack[a]())
						end
						return nil
					end, atPc),
						0
				end
				if nargs == 0 then
					return regMeta(function(stack: Registers): Handler?
						storeMultret(stack, a, stack[a]())
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 1 then
					return regMeta(function(stack: Registers): Handler?
						storeMultret(stack, a, stack[a](stack[a1]))
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 2 then
					return regMeta(function(stack: Registers): Handler?
						storeMultret(stack, a, stack[a](stack[a1], stack[a2]))
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs == 3 then
					return regMeta(function(stack: Registers): Handler?
						storeMultret(stack, a, stack[a](stack[a1], stack[a2], stack[a3]))
						return callCont(stack)
					end, atPc),
						callDepth
				elseif nargs > 3 then
					local lastArg = a + nargs
					return regMeta(function(stack: Registers): Handler?
						storeMultret(stack, a, stack[a](hostUnpack(stack, a1, lastArg)))
						return callCont(stack)
					end, atPc),
						callDepth
				end
				local a4 = a + 4
				return regMeta(function(stack: Registers): Handler?
					local top = (stack[5] :: number) - 1
					local n = top - a1
					if n == 0 then
						storeMultret(stack, a, stack[a](stack[a1]))
					elseif n == 1 then
						storeMultret(stack, a, stack[a](stack[a1], stack[a2]))
					elseif n == 2 then
						storeMultret(stack, a, stack[a](stack[a1], stack[a2], stack[a3]))
					elseif n == 3 then
						storeMultret(stack, a, stack[a](stack[a1], stack[a2], stack[a3], stack[a4]))
					elseif n > 3 then
						storeMultret(stack, a, stack[a](hostUnpack(stack, a1, top)))
					else
						storeMultret(stack, a, stack[a]())
					end
					return callCont(stack)
				end, atPc),
					callDepth
			end
		-- FASTCALL family
		elseif
			op == LOP_FASTCALL
			or op == LOP_FASTCALL1
			or op == LOP_FASTCALL2
			or op == LOP_FASTCALL2K
			or op == LOP_FASTCALL3
		then
			local fc = if pdata ~= nil
				then (if pdata.fcInfo ~= nil then pdata.fcInfo[atPc] else nil)
				else Verifier.resolveFastcallDesc(code, atPc, kValues)
			if fc ~= nil and fc.handler ~= nil then
				local ra = fc.ra + REGISTER_BASE
				local effOp = op
				local bSlot = b
				local cSlot = if op == LOP_FASTCALL2
					then d + REG_OFFSET
					elseif op == LOP_FASTCALL3 then bit32.band(d, 0xff) + REG_OFFSET
					else 0
				local dSlot = if op == LOP_FASTCALL3 then bit32.band(bit32.rshift(d, 8), 0xff) + REG_OFFSET else 0
				if op == LOP_FASTCALL and fc.callB >= 2 and fc.callB <= 4 then
					effOp = if fc.callB == 2
						then LOP_FASTCALL1
						elseif fc.callB == 3 then LOP_FASTCALL2
						else LOP_FASTCALL3
					bSlot, cSlot, dSlot = ra + 1, ra + 2, ra + 3
				end
				local kv = if op == LOP_FASTCALL2K then kVals[d + 1] else nil
				local afterPc = fc.afterCallPc
				local afterIsLatch = enc ~= nil and afterPc == enc.latchPc
				local afterFn: Handler = nil :: any
				local chainAfter = false
				local patchAfter = false
				if not afterIsLatch and afterPc <= clen then
					local af, chA, patchA = resolveEdge(atPc, afterPc, true)
					afterFn, chainAfter, patchAfter = af, chA, patchA
					if patchA then
						linkLater(afterPc, function(h: Handler)
							afterFn = h
						end)
					end
				end
				local rootName: string? = ROOT_BIT_TO_NAME[fc.rootBit]
				local allowDirectFc = not patchAfter
					and not patchNext
					and (canFoldStatic or (isPureCleanEnv and rootName ~= nil) or envExternallyImmutable)
				if allowDirectFc then
					local tailRetMode = 0
					if insOp[afterPc] == LOP_RETURN and insA[afterPc] == ra then
						if fixedRetKind == 1 and fc.callNresults == 1 then
							tailRetMode = 1
						elseif fc.callNresults < 0 and insB[afterPc] == 0 then
							tailRetMode = 2
						end
					end
					local directFcH, pureNoFallback = makeDirectFastcallHandler(
						ctx,
						env,
						effOp,
						fc.bfid,
						bSlot,
						cSlot,
						dSlot,
						kv,
						ra,
						fc.callB,
						fc.callNresults,
						fc.rootBit,
						fastTableWrite,
						afterIsLatch,
						chainAfter,
						afterFn,
						nextFn,
						tailRetMode,
						chainNext
					)
					if directFcH ~= nil then
						local outDepth = if tailRetMode > 0 or afterIsLatch
							then 0
							elseif chainAfter then (chainDepth[afterPc] or 0) + 1
							else 0
						if canFoldStatic then
							if pureNoFallback and (chainAfter or afterIsLatch or tailRetMode > 0) then
								noTrampolineAt[atPc] = true
							end
							return regMeta(directFcH, atPc), outDepth
						elseif isPureCleanEnv and rootName ~= nil then
							local rn: string = rootName
							local expectedRaw = rawget(env, rn)
							local innerH = regMeta(directFcH, atPc)
							return regMeta(function(stack: Registers): Handler?
								if rawget(env, rn) == expectedRaw and ctx.policyEpoch == compiledEpoch then
									return innerH(stack)
								end
								return nextFn
							end, atPc),
								outDepth
						else
							local innerH = regMeta(directFcH, atPc)
							return regMeta(function(stack: Registers): Handler?
								if ctx.policyEpoch == compiledEpoch then
									return innerH(stack)
								end
								return nextFn
							end, atPc),
								outDepth
						end
					end
				end
			end
			-- Unsupported or unsafe fastcall: fall through to GETIMPORT + CALL.
			if chainNext then
				noTrampolineAt[atPc] = true
				return nextFn, chainDepth[nxt] or 0
			end
			return regMeta(function(_stack: Registers): Handler?
				return nextFn
			end, atPc), 0
		elseif op == LOP_FASTPCALL then
			local callPc = atPc + 1 + c
			if (a == 0 or a == 1) and (canFoldStatic or isPureCleanEnv) and insOp[callPc] == LOP_CALL then
				local callB, callC = insB[callPc], insC[callPc]
				local ra = insA[callPc]
				local afterPc = nextPcOf[callPc]
				local afterIsLatch = enc ~= nil and afterPc == enc.latchPc
				local afterFn: Handler = if afterIsLatch then LATCH_RET else nil :: any
				local chainAfter = false
				local patchAfter = false
				if not afterIsLatch and afterPc <= clen then
					local af, chA, patchA = resolveEdge(atPc, afterPc, true)
					afterFn, chainAfter, patchAfter = af, chA, patchA
					if patchA then
						linkLater(afterPc, function(h: Handler)
							afterFn = h
						end)
					end
				end
				if
					a == 0
					and bit32.btest(ctx.safeRootsMask, RuntimeEnv.ROOT_BIT_PCALL)
					and not patchAfter
					and callB >= 2
					and callB <= 4
					and callC >= 2
					and callC <= 5
				then
					local expectedPcallRaw = if not canFoldStatic then rawget(env, "pcall") else nil
					local afterCont: Handler = if chainAfter
						then afterFn
						elseif afterIsLatch then LATCH_HANDLER
						else function(_stack: Registers): Handler?
							return afterFn
						end
					if canFoldStatic and (chainAfter or afterIsLatch) then
						noTrampolineAt[atPc] = true
					end
					local pNrets = callC - 1
					local pHandler = if pNrets == 2
						then DirectCallFast.pcall(
							ra,
							callB - 2,
							afterCont,
							nextFn,
							if not canFoldStatic then env else nil,
							expectedPcallRaw,
							ctx,
							compiledEpoch
						)
						else DirectCallFast.pcallN(
							ra,
							callB - 2,
							pNrets,
							afterCont,
							nextFn,
							if not canFoldStatic then env else nil,
							expectedPcallRaw,
							ctx,
							compiledEpoch
						)
					return regMeta(pHandler, atPc), if chainAfter then (chainDepth[afterPc] or 0) + 1 else 0
				elseif a == 1 and canFoldStatic and not patchAfter and (callB == 3 or callB == 4) and callC == 3 then
					if insOp[atPc + 1] == LOP_GETIMPORT and insK[atPc + 1] == directXpcall then
						local afterCont: Handler = if chainAfter
							then afterFn
							elseif afterIsLatch then LATCH_HANDLER
							else function(_stack: Registers): Handler?
								return afterFn
							end
						if chainAfter or afterIsLatch then
							noTrampolineAt[atPc] = true
						end
						return regMeta(DirectCallFast.xpcall(ra, callB - 1, afterCont), atPc),
							if chainAfter then (chainDepth[afterPc] or 0) + 1 else 0
					end
				end
			end
			-- Fallback to the following GETIMPORT(pcall) + CALL (uses directPcall / directXpcall).
			if chainNext then
				noTrampolineAt[atPc] = true
				return nextFn, chainDepth[nxt] or 0
			end
			return regMeta(function(_stack: Registers): Handler?
				return nextFn
			end, atPc), 0
		elseif op == LOP_CMPPROTO then
			local expectedFunid = k :: number
			local tgtPc = atPc + 1 + d
			local tFn, chT, patchT = resolveEdge(atPc, tgtPc, true)
			if patchT then
				linkLater(tgtPc, function(h: Handler)
					tFn = h
				end)
			end
			return regMeta(function(stack: Registers): Handler?
				local fn = stack[a]
				local cmeta = getClosureMeta(fn)
				local fid = if cmeta ~= nil then (cmeta.proto :: any).funid else nil
				if
					cmeta ~= nil
					and (fid == expectedFunid or (fid == nil and cmeta.ctx == ctx and cmeta.proto.id == expectedFunid))
				then
					return if chainNext then nextFn(stack) else nextFn
				end
				return if chT then tFn(stack) else tFn
			end, atPc),
				0
		-- Return
		elseif op == LOP_RETURN then
			if fixedRetKind == 0 then
				return regMeta(function(_stack: Registers): Handler?
					return nil
				end, atPc), 0
			elseif fixedRetKind == 1 then
				return regMeta(function(stack: Registers): Handler?
					stack[1] = stack[a]
					return nil
				end, atPc),
					0
			elseif fixedRetKind == 2 then
				local a1 = a + 1
				return regMeta(function(stack: Registers): Handler?
					stack[1] = stack[a]
					stack[2] = stack[a1]
					return nil
				end, atPc),
					0
			end
			-- General return: store nrets in stack[3], retStart in stack[5], or inline 0/1/2.
			if b == 1 then
				return regMeta(function(stack: Registers): Handler?
					stack[3] = 0
					return nil
				end, atPc), 0
			elseif b == 2 then
				return regMeta(function(stack: Registers): Handler?
					stack[1] = stack[a]
					stack[3] = 1
					return nil
				end, atPc),
					0
			elseif b == 3 then
				local a1 = a + 1
				return regMeta(function(stack: Registers): Handler?
					stack[1] = stack[a]
					stack[2] = stack[a1]
					stack[3] = 2
					return nil
				end, atPc),
					0
			elseif b > 3 then
				local nrets = b - 1
				return regMeta(function(stack: Registers): Handler?
					stack[5] = a
					stack[3] = nrets
					return nil
				end, atPc),
					0
			else
				return regMeta(function(stack: Registers): Handler?
					local top = stack[5] :: number
					local nrets = top - a
					if nrets <= 0 then
						stack[3] = 0
					elseif nrets == 1 then
						stack[1] = stack[a]
						stack[3] = 1
					elseif nrets == 2 then
						stack[1] = stack[a]
						stack[2] = stack[a + 1]
						stack[3] = 2
					else
						stack[3] = nrets
						stack[5] = a
					end
					return nil
				end, atPc),
					0
			end
		-- Jumps & Branches
		elseif op == LOP_JUMP or op == LOP_JUMPBACK or op == LOP_JUMPX then
			local tgtPc = nxt + d
			local allowCh = op ~= LOP_JUMPBACK
			local tFn, chT, patchT = resolveEdge(atPc, tgtPc, allowCh)
			if patchT then
				linkLater(tgtPc, function(h: Handler)
					tFn = h
				end)
			end
			if chT then
				return tFn, chainDepth[tgtPc] or 0
			end
			return regMeta(function(_stack: Registers): Handler?
				return tFn
			end, atPc), 0
		elseif op == LOP_JUMPIF or op == LOP_JUMPIFNOT then
			local tgtPc = nxt + d
			local tFn, chT, patchT = resolveEdge(atPc, tgtPc, true)
			if patchT then
				linkLater(tgtPc, function(h: Handler)
					tFn = h
				end)
			end
			local tDepth = if chT then (chainDepth[tgtPc] or 0) + 1 else 0
			local bDepth = if tDepth > nextDepth then tDepth else nextDepth
			local tCont: Handler = if chT
				then tFn
				else function(_stack: Registers): Handler?
					return tFn
				end
			local onTrue = if op == LOP_JUMPIF then tCont else nextCont
			local onFalse = if op == LOP_JUMPIF then nextCont else tCont
			return function(stack: Registers): Handler?
				if stack[a] then
					return onTrue(stack)
				end
				return onFalse(stack)
			end,
				bDepth
		elseif
			op == LOP_JUMPIFEQ
			or op == LOP_JUMPIFLE
			or op == LOP_JUMPIFLT
			or op == LOP_JUMPIFNOTEQ
			or op == LOP_JUMPIFNOTLE
			or op == LOP_JUMPIFNOTLT
		then
			local tgtPc = nxt - 1 + d
			local tFn, chT, patchT = resolveEdge(atPc, tgtPc, true)
			if patchT then
				linkLater(tgtPc, function(h: Handler)
					tFn = h
				end)
			end
			local tDepth = if chT then (chainDepth[tgtPc] or 0) + 1 else 0
			local bDepth = if tDepth > nextDepth then tDepth else nextDepth
			local tCont: Handler = if chT
				then tFn
				else function(_stack: Registers): Handler?
					return tFn
				end
			if op == LOP_JUMPIFEQ or op == LOP_JUMPIFNOTEQ then
				local onTrue = if op == LOP_JUMPIFEQ then tCont else nextCont
				local onFalse = if op == LOP_JUMPIFEQ then nextCont else tCont
				return regMeta(function(stack: Registers): Handler?
					if stack[a] == stack[c] then
						return onTrue(stack)
					end
					return onFalse(stack)
				end, atPc),
					bDepth
			elseif op == LOP_JUMPIFLT or op == LOP_JUMPIFNOTLT then
				local onTrue = if op == LOP_JUMPIFLT then tCont else nextCont
				local onFalse = if op == LOP_JUMPIFLT then nextCont else tCont
				return regMeta(function(stack: Registers): Handler?
					if stack[a] < stack[c] then
						return onTrue(stack)
					end
					return onFalse(stack)
				end, atPc),
					bDepth
			else
				local onTrue = if op == LOP_JUMPIFLE then tCont else nextCont
				local onFalse = if op == LOP_JUMPIFLE then nextCont else tCont
				return regMeta(function(stack: Registers): Handler?
					if stack[a] <= stack[c] then
						return onTrue(stack)
					end
					return onFalse(stack)
				end, atPc),
					bDepth
			end
		elseif op == LOP_JUMPXEQKNIL or op == LOP_JUMPXEQKB or op == LOP_JUMPXEQKN or op == LOP_JUMPXEQKS then
			local tgtPc = nxt - 1 + d
			local kv = k
			local notFlag = insUvMut[atPc] == true
			local tFn, chT, patchT = resolveEdge(atPc, tgtPc, true)
			if patchT then
				linkLater(tgtPc, function(h: Handler)
					tFn = h
				end)
			end
			local tDepth = if chT then (chainDepth[tgtPc] or 0) + 1 else 0
			local bDepth = if tDepth > nextDepth then tDepth else nextDepth
			local tCont: Handler = if chT
				then tFn
				else function(_stack: Registers): Handler?
					return tFn
				end
			local onEq = if notFlag then nextCont else tCont
			local onNe = if notFlag then tCont else nextCont
			return regMeta(function(stack: Registers): Handler?
				if stack[a] == kv then
					return onEq(stack)
				end
				return onNe(stack)
			end, atPc),
				bDepth
		-- Host-driven general loops!
		elseif op == LOP_FORNPREP then
			local span = loopByPrep[atPc]
			if span ~= nil then
				if not span.singleStep then
					local allDirect = true
					for p = span.bodyStartPc, span.latchPc - 1 do
						if compiledOps[p] ~= nil and not fusedTail[p] and not noTrampolineAt[p] then
							allDirect = false
							break
						end
					end
					if allDirect then
						span.singleStep = true
					end
				end
				local bodyStart = compiledOps[span.bodyStartPc]
				if bodyStart == nil then
					linkLater(span.bodyStartPc, function(h: Handler)
						bodyStart = h
					end)
				end
				local afterIsLatch = enc ~= nil and span.afterLoopPc == enc.latchPc
				local afterFn: Handler = nil :: any
				if not afterIsLatch and span.afterLoopPc <= clen then
					local af, _, patchA = resolveEdge(atPc, span.afterLoopPc, false)
					afterFn = af
					if patchA then
						linkLater(span.afterLoopPc, function(h: Handler)
							afterFn = h
						end)
					end
				end
				local aLim, aStep, aIdx = a, a + 1, a + 2
				if span.singleStep and not span.canExit then
					local inlineRunner, inlinePc = DirectProtoHelpers.buildFornBodyRunner(
						aIdx,
						span.bodyStartPc,
						span.latchPc,
						insOp,
						insA,
						insB,
						insC,
						insK,
						nextPcOf,
						cs.jumpTargets,
						fastLine
					)
					if inlineRunner ~= nil then
						local runnerFn: (Registers, number, number, number) -> () = inlineRunner
						regMeta(runnerFn :: any, inlinePc)
						return regMeta(function(stack: Registers): Handler?
							local init, lim, step = stack[aIdx], stack[aLim], stack[aStep]
							if type(init) ~= "number" or type(lim) ~= "number" or type(step) ~= "number" then
								init, lim, step = coerceFornArgs(init, lim, step)
							end
							stack[aLim], stack[aStep] = lim, step
							runnerFn(stack, init :: number, lim :: number, step :: number)
							return if afterIsLatch then LATCH_RET else afterFn
						end, atPc),
							0
					end
					return regMeta(function(stack: Registers): Handler?
						local init, lim, step = stack[aIdx], stack[aLim], stack[aStep]
						if type(init) ~= "number" or type(lim) ~= "number" or type(step) ~= "number" then
							init, lim, step = coerceFornArgs(init, lim, step)
						end
						stack[aLim], stack[aStep] = lim, step
						for idx = init :: number, lim :: number, step :: number do
							stack[aIdx] = idx
							bodyStart(stack)
						end
						return if afterIsLatch then LATCH_RET else afterFn
					end, atPc),
						0
				elseif not span.canExit then
					return regMeta(function(stack: Registers): Handler?
						local init, lim, step = stack[aIdx], stack[aLim], stack[aStep]
						if type(init) ~= "number" or type(lim) ~= "number" or type(step) ~= "number" then
							init, lim, step = coerceFornArgs(init, lim, step)
						end
						stack[aLim], stack[aStep] = lim, step
						for idx = init :: number, lim :: number, step :: number do
							stack[aIdx] = idx
							local fn: Handler? = bodyStart(stack)
							if fn then
								repeat
									fn = (fn :: Handler)(stack)
								until not fn
							end
						end
						return if afterIsLatch then LATCH_RET else afterFn
					end, atPc),
						0
				end
				local function loopEarlyExit(stack: Registers): Handler?
					local exitFn = stack[6]
					if exitFn ~= nil then
						stack[6] = nil
						return exitFn
					end
					return nil
				end
				if span.singleStep then
					return regMeta(function(stack: Registers): Handler?
						local init, lim, step = stack[aIdx], stack[aLim], stack[aStep]
						if type(init) ~= "number" or type(lim) ~= "number" or type(step) ~= "number" then
							init, lim, step = coerceFornArgs(init, lim, step)
						end
						stack[aLim], stack[aStep] = lim, step
						for idx = init :: number, lim :: number, step :: number do
							stack[aIdx] = idx
							if bodyStart(stack) == nil then
								return loopEarlyExit(stack)
							end
						end
						return if afterIsLatch then LATCH_RET else afterFn
					end, atPc),
						0
				end
				return regMeta(function(stack: Registers): Handler?
					local init, lim, step = stack[aIdx], stack[aLim], stack[aStep]
					if type(init) ~= "number" or type(lim) ~= "number" or type(step) ~= "number" then
						init, lim, step = coerceFornArgs(init, lim, step)
					end
					stack[aLim], stack[aStep] = lim, step
					for idx = init :: number, lim :: number, step :: number do
						stack[aIdx] = idx
						local fn: Handler? = bodyStart(stack)
						if fn then
							repeat
								fn = (fn :: Handler)(stack)
							until not fn
						end
						if fn == nil then
							return loopEarlyExit(stack)
						end
					end
					return if afterIsLatch then LATCH_RET else afterFn
				end, atPc),
					0
			end
			-- Fallback non-canonical FORNPREP
			local skipPc = nxt + d
			local skipFn, _, patchS = resolveEdge(atPc, skipPc, false)
			if patchS then
				linkLater(skipPc, function(h: Handler)
					skipFn = h
				end)
			end
			local aLim, aStep, aIdx = a, a + 1, a + 2
			return regMeta(function(stack: Registers): Handler?
				local rawInit = stack[aIdx]
				local init = tonumber(rawInit)
				if init == nil then
					hostError("invalid 'for' initial value (number expected, got " .. typeofFn(rawInit) .. ")", 0)
				end
				local rawLim = stack[aLim]
				local lim = tonumber(rawLim)
				if lim == nil then
					hostError("invalid 'for' limit (number expected, got " .. typeofFn(rawLim) .. ")", 0)
				end
				local rawStep = stack[aStep]
				local step = tonumber(rawStep)
				if step == nil then
					hostError("invalid 'for' step (number expected, got " .. typeofFn(rawStep) .. ")", 0)
				end
				stack[aLim], stack[aStep], stack[aIdx] = lim, step, init
				if
					((step :: number) > 0 and (init :: number) > (lim :: number))
					or ((step :: number) <= 0 and (init :: number) < (lim :: number))
				then
					return skipFn
				end
				return nextFn
			end, atPc),
				0
		elseif op == LOP_FORNLOOP then
			if loopByLatch[atPc] ~= nil then
				return regMeta(function(_stack: Registers): Handler?
					return LATCH_RET
				end, atPc), 0
			end
			local tgtPc = nxt + d
			local tFn, _, patchT = resolveEdge(atPc, tgtPc, false)
			if patchT then
				linkLater(tgtPc, function(h: Handler)
					tFn = h
				end)
			end
			local aLim, aStep, aIdx = a, a + 1, a + 2
			return regMeta(function(stack: Registers): Handler?
				local step = stack[aStep] :: number
				local idx = (stack[aIdx] :: number) + step
				stack[aIdx] = idx
				if if step > 0 then idx <= (stack[aLim] :: number) else idx >= (stack[aLim] :: number) then
					return tFn
				end
				return nextFn
			end, atPc),
				0
		elseif op == LOP_FORGPREP_INEXT or op == LOP_FORGPREP_NEXT or op == LOP_FORGPREP then
			local span = loopByPrep[atPc]
			if span ~= nil then
				local bodyStart = compiledOps[span.bodyStartPc]
				if bodyStart == nil then
					linkLater(span.bodyStartPc, function(h: Handler)
						bodyStart = h
					end)
				end
				local afterIsLatch = enc ~= nil and span.afterLoopPc == enc.latchPc
				local afterFn: Handler = nil :: any
				if not afterIsLatch and span.afterLoopPc <= clen then
					local af, _, patchA = resolveEdge(atPc, span.afterLoopPc, false)
					afterFn = af
					if patchA then
						linkLater(span.afterLoopPc, function(h: Handler)
							afterFn = h
						end)
					end
				end
				local a1, a2, a3, a4 = a + 1, a + 2, a + 3, a + 4
				local nvars = span.nvars

				local function loopEarlyExit(stack: Registers): Handler?
					local exitFn = stack[6]
					if exitFn ~= nil then
						stack[6] = nil
						return exitFn
					end
					return nil
				end
				local function runPairForgFallback(
					stack: Registers,
					gen: any,
					state: any,
					ctrl: any,
					a2: number,
					a3: number,
					a4: number
				): Handler?
					while true do
						local v1, v2 = gen(state, ctrl)
						if v1 == nil then
							break
						end
						ctrl = v1
						stack[a2] = v1
						stack[a3] = v1
						stack[a4] = v2
						local fn: Handler? = bodyStart(stack)
						if fn then
							repeat
								fn = (fn :: Handler)(stack)
							until not fn
						end
						if fn == nil then
							return loopEarlyExit(stack)
						end
					end
					return if afterIsLatch then LATCH_RET else afterFn
				end
				local isSingle = span.singleStep
				if not span.canExit and not isSingle then
					local allDirect = true
					for p = span.bodyStartPc, span.latchPc - 1 do
						if compiledOps[p] ~= nil and not fusedTail[p] and not noTrampolineAt[p] then
							allDirect = false
							break
						end
					end
					if allDirect then
						isSingle = true
						span.singleStep = true
					end
				end
				if op == LOP_FORGPREP_INEXT then
					return regMeta(function(stack: Registers): Handler?
						local gen, state, ctrl = stack[a], stack[a1], stack[a2]
						if type(gen) ~= "function" then
							hostError("attempt to iterate over a " .. typeofFn(gen) .. " value", 0)
						end
						if gen == DirectProtoHelpers.hostInext and type(state) == "table" and ctrl == 0 then
							local tbl: { any } = state
							local idx = 1
							if hostGetmetatable(tbl) == nil then
								if isSingle then
									while true do
										local v = tbl[idx]
										if v == nil then
											break
										end
										stack[a3] = idx
										stack[a4] = v
										bodyStart(stack)
										idx += 1
									end
									return if afterIsLatch then LATCH_RET else afterFn
								end
								while true do
									local v = tbl[idx]
									if v == nil then
										break
									end
									stack[a2] = idx
									stack[a3] = idx
									stack[a4] = v
									local fn: Handler? = bodyStart(stack)
									if fn then
										repeat
											fn = (fn :: Handler)(stack)
										until not fn
									end
									if fn == nil then
										return loopEarlyExit(stack)
									end
									idx += 1
								end
								return if afterIsLatch then LATCH_RET else afterFn
							end
							while true do
								local v = hostRawget(tbl, idx)
								if v == nil then
									break
								end
								stack[a2] = idx
								stack[a3] = idx
								stack[a4] = v
								local fn: Handler? = bodyStart(stack)
								if fn then
									repeat
										fn = (fn :: Handler)(stack)
									until not fn
								end
								if fn == nil then
									return loopEarlyExit(stack)
								end
								idx += 1
							end
							return if afterIsLatch then LATCH_RET else afterFn
						end
						return runPairForgFallback(stack, gen, state, ctrl, a2, a3, a4)
					end, atPc),
						0
				elseif op == LOP_FORGPREP_NEXT then
					return regMeta(function(stack: Registers): Handler?
						local gen, state, ctrl = stack[a], stack[a1], stack[a2]
						if type(gen) ~= "function" then
							hostError("attempt to iterate over a " .. typeofFn(gen) .. " value", 0)
						end
						if
							(gen == hostNext or gen == hostPairsNext or gen == RuntimeEnv.vmNext)
							and type(state) == "table"
						then
							if ctrl == nil and hostGetmetatable(state) == nil then
								if isSingle then
									for kIt, vIt in state do
										stack[a3] = kIt
										stack[a4] = vIt
										bodyStart(stack)
									end
									return if afterIsLatch then LATCH_RET else afterFn
								end
								for kIt, vIt in state do
									stack[a2] = kIt
									stack[a3] = kIt
									stack[a4] = vIt
									local fn: Handler? = bodyStart(stack)
									if fn then
										repeat
											fn = (fn :: Handler)(stack)
										until not fn
									end
									if fn == nil then
										return loopEarlyExit(stack)
									end
								end
								return if afterIsLatch then LATCH_RET else afterFn
							end
							for kIt, vIt in hostNext, state, ctrl do
								stack[a2] = kIt
								stack[a3] = kIt
								stack[a4] = vIt
								local fn: Handler? = bodyStart(stack)
								if fn then
									repeat
										fn = (fn :: Handler)(stack)
									until not fn
								end
								if fn == nil then
									return loopEarlyExit(stack)
								end
							end
							return if afterIsLatch then LATCH_RET else afterFn
						end
						return runPairForgFallback(stack, gen, state, ctrl, a2, a3, a4)
					end, atPc),
						0
				else
					-- Generalized FORGPREP (table __iter / table direct iteration / custom iterator function)
					local function callIterMetamethod(iter: any, obj: any): (any, any, any)
						local g, s, c
						string.gsub("a", "a", function()
							g, s, c = iter(obj)
							return ""
						end, 1)
						return g, s, c
					end
					local function runTableForg(stack: Registers, tbl: any): Handler?
						if nvars == 2 then
							if isSingle then
								for kIt, vIt in tbl do
									stack[a3] = kIt
									stack[a4] = vIt
									bodyStart(stack)
								end
								return if afterIsLatch then LATCH_RET else afterFn
							end
							for kIt, vIt in tbl do
								stack[a3] = kIt
								stack[a4] = vIt
								local fn: Handler? = bodyStart(stack)
								if fn then
									repeat
										fn = (fn :: Handler)(stack)
									until not fn
								end
								if fn == nil then
									return loopEarlyExit(stack)
								end
							end
							return if afterIsLatch then LATCH_RET else afterFn
						elseif nvars == 1 then
							if isSingle then
								for kIt in tbl do
									stack[a3] = kIt
									bodyStart(stack)
								end
								return if afterIsLatch then LATCH_RET else afterFn
							end
							for kIt in tbl do
								stack[a3] = kIt
								local fn: Handler? = bodyStart(stack)
								if fn then
									repeat
										fn = (fn :: Handler)(stack)
									until not fn
								end
								if fn == nil then
									return loopEarlyExit(stack)
								end
							end
							return if afterIsLatch then LATCH_RET else afterFn
						end
						for kIt, vIt in tbl do
							stack[a2] = kIt
							stack[a3] = kIt
							if nvars >= 2 then
								stack[a4] = vIt
							end
							for vi = 3, nvars do
								stack[a + 2 + vi] = nil
							end
							local fn: Handler? = bodyStart(stack)
							if fn then
								repeat
									fn = (fn :: Handler)(stack)
								until not fn
							end
							if fn == nil then
								return loopEarlyExit(stack)
							end
						end
						return if afterIsLatch then LATCH_RET else afterFn
					end
					return regMeta(function(stack: Registers): Handler?
						local gen, state, ctrl = stack[a], stack[a1], stack[a2]
						if type(gen) == "table" then
							local mt = RuntimeEnv.getInternalMetatable(gen)
							local iter: any = if mt ~= nil then mt.__iter else nil
							if iter ~= nil then
								gen, state, ctrl = callIterMetamethod(iter, gen)
								stack[a], stack[a1], stack[a2] = gen, state, ctrl
							elseif mt == nil or mt.__call == nil then
								-- Luau generalized table iteration (native C++ FORGLOOP, zero next() call!)
								return runTableForg(stack, gen)
							end
						elseif type(gen) ~= "function" then
							local mt = RuntimeEnv.getInternalMetatable(gen)
							local iter: any = if mt ~= nil then mt.__iter else nil
							if iter ~= nil then
								gen, state, ctrl = callIterMetamethod(iter, gen)
								stack[a], stack[a1], stack[a2] = gen, state, ctrl
							elseif mt == nil or mt.__call == nil then
								hostError("attempt to iterate over a " .. typeofFn(gen) .. " value", 0)
							end
						end
						-- Fast native next loop if gen is hostNext or vmNext
						if
							(gen == hostNext or gen == hostPairsNext or gen == RuntimeEnv.vmNext)
							and type(state) == "table"
							and nvars <= 2
						then
							if ctrl == nil and hostGetmetatable(state) == nil then
								return runTableForg(stack, state)
							end
							for kIt, vIt in hostNext, state, ctrl do
								stack[a2] = kIt
								stack[a3] = kIt
								if nvars == 2 then
									stack[a4] = vIt
								end
								local fn: Handler? = bodyStart(stack)
								if fn then
									repeat
										fn = (fn :: Handler)(stack)
									until not fn
								end
								if fn == nil then
									return loopEarlyExit(stack)
								end
							end
							return if afterIsLatch then LATCH_RET else afterFn
						end
						-- Custom iterator function (specialized for 1, 2, or N vars; zero-alloc Direct closure check + isSingle!)
						local isHostIter = type(gen) == "function" and not DirectCallFast.isDirectClosure(gen)
						if nvars == 1 then
							if isSingle and not isHostIter then
								while true do
									local v1 = gen(state, ctrl)
									if v1 == nil then
										break
									end
									ctrl = v1
									stack[a2] = v1
									stack[a3] = v1
									bodyStart(stack)
								end
							elseif isSingle then
								while true do
									local v1 = gen(state, ctrl)
									if v1 == nil then
										break
									end
									if type(v1) ~= "string" and type(v1) ~= "number" and isHostTaintType(v1) then
										v1 = RuntimeEnv.wrapExtractedValue(v1, nil)
									end
									ctrl = v1
									stack[a2] = v1
									stack[a3] = v1
									bodyStart(stack)
								end
							else
								while true do
									local v1 = gen(state, ctrl)
									if v1 == nil then
										break
									end
									if isHostIter and isHostTaintType(v1) then
										v1 = RuntimeEnv.wrapExtractedValue(v1, nil)
									end
									ctrl = v1
									stack[a2] = v1
									stack[a3] = v1
									local fn: Handler? = bodyStart(stack)
									if fn then
										repeat
											fn = (fn :: Handler)(stack)
										until not fn
									end
									if fn == nil then
										return loopEarlyExit(stack)
									end
								end
							end
						elseif nvars == 2 then
							if isSingle and not isHostIter then
								while true do
									local v1, v2 = gen(state, ctrl)
									if v1 == nil then
										break
									end
									ctrl = v1
									stack[a2] = v1
									stack[a3] = v1
									stack[a4] = v2
									bodyStart(stack)
								end
							else
								while true do
									local v1, v2 = gen(state, ctrl)
									if v1 == nil then
										break
									end
									if isHostIter then
										if isHostTaintType(v1) then
											v1 = RuntimeEnv.wrapExtractedValue(v1, nil)
										end
										if isHostTaintType(v2) then
											v2 = RuntimeEnv.wrapExtractedValue(v2, nil)
										end
									end
									ctrl = v1
									stack[a2] = v1
									stack[a3] = v1
									stack[a4] = v2
									local fn: Handler? = bodyStart(stack)
									if fn then
										repeat
											fn = (fn :: Handler)(stack)
										until not fn
									end
									if fn == nil then
										return loopEarlyExit(stack)
									end
								end
							end
						else
							while true do
								storeFixedRets(stack, a3, nvars, gen(state, ctrl))
								local v1 = stack[a3]
								if v1 == nil then
									break
								end
								if isHostIter then
									for vi = 0, nvars - 1 do
										local rv = stack[a3 + vi]
										if isHostTaintType(rv) then
											stack[a3 + vi] = RuntimeEnv.wrapExtractedValue(rv, nil)
										end
									end
									v1 = stack[a3]
								end
								ctrl = v1
								stack[a2] = v1
								local fn: Handler? = bodyStart(stack)
								if fn then
									repeat
										fn = (fn :: Handler)(stack)
									until not fn
								end
								if fn == nil then
									return loopEarlyExit(stack)
								end
							end
						end
						return if afterIsLatch then LATCH_RET else afterFn
					end, atPc),
						0
				end
			end
			-- Non-canonical FORGPREP fallback: jump directly to FORGLOOP
			local latchPc = nxt + d
			local lFn, _, patchL = resolveEdge(atPc, latchPc, false)
			if patchL then
				linkLater(latchPc, function(h: Handler)
					lFn = h
				end)
			end
			return regMeta(function(_stack: Registers): Handler?
				return lFn
			end, atPc), 0
		elseif op == LOP_FORGLOOP then
			if loopByLatch[atPc] ~= nil then
				return regMeta(function(_stack: Registers): Handler?
					return LATCH_RET
				end, atPc), 0
			end
			local tgtPc, nvars = atPc + 1 + d, bit32.band(code[atPc + 1], 0xff)
			local tFn, _, patchT = resolveEdge(atPc, tgtPc, false)
			if patchT then
				linkLater(tgtPc, function(h: Handler)
					tFn = h
				end)
			end
			local a1, a2, a3 = a + 1, a + 2, a + 3
			return regMeta(function(stack: Registers): Handler?
				local gen = stack[a]
				if type(gen) == "table" then
					local nk, nv = hostNext(gen, stack[a2])
					if nk == nil then
						return nextFn
					end
					stack[a2], stack[a3] = nk, nk
					if nvars >= 2 then
						stack[a + 4] = nv
					end
					return tFn
				end
				storeFixedRets(stack, a3, nvars, (gen :: any)(stack[a1], stack[a2]))
				if stack[a3] == nil then
					return nextFn
				end
				stack[a2] = stack[a3]
				return tFn
			end, atPc),
				0
		end

		hostError("unsupported opcode in Direct VM: " .. tostring(op), 0)
		return regMeta(function(_stack: Registers): Handler?
			return nil
		end, atPc), 0
	end

	local NO_FUSE_OPS: { [number]: boolean } = DirectProtoHelpers.NO_FUSE_OPS
	local STRAIGHT_LINE_OPS: { [number]: boolean } = DirectProtoHelpers.STRAIGHT_LINE_OPS

	local function decodePass1(
		cs: any,
		code: { number },
		clen: number,
		kVals: { [number]: any },
		kValues: { any },
		pdata: PredecodedProto?,
		childProtos: { number },
		allProtos: { Proto },
		protoMut: { boolean }?,
		canFoldStatic: boolean,
		singleDirectUpval: boolean,
		multiUnboxedCount: number
	): (number, boolean, boolean, boolean, boolean, boolean, boolean, number?)
		local insOp: { [number]: number }, insA: { [number]: number }, insB: { [number]: number }, insC: { [number]: number }, insD: { [number]: number }, insK: { [number]: any }, insUvMut: { [number]: boolean? } =
			cs.insOp, cs.insA, cs.insB, cs.insC, cs.insD, cs.insK, cs.insUvMut
		local nextPcOf: { [number]: number }, jumpTargets: { [number]: boolean }, pcList: { number } =
			cs.nextPcOf, cs.jumpTargets, cs.pcList
		local loopByPrep: { [number]: LoopSpan }, loopByLatch: { [number]: LoopSpan }, whileByHead: { [number]: LoopSpan }, dupWhileHead: { [number]: boolean } =
			cs.loopByPrep, cs.loopByLatch, cs.whileByHead, cs.dupWhileHead

		local npc = 0
		local hasOpenUvCap = false
		local hasOpenTop = false
		local hasImport = false
		local hasLoops = false
		local hasWhile = false
		local hasBackJump = false
		local fixedRetKindRaw: number? = nil

		local pc = 1
		while pc <= clen do
			npc += 1
			pcList[npc] = pc
			local insn = code[pc]
			local op = bit32.band(insn, 0xff)
			local aRaw = bit32.band(bit32.rshift(insn, 8), 0xff)
			local dRaw = bit32.rshift(insn, 16)
			local bRaw = bit32.band(dRaw, 0xff)
			local cRaw = bit32.rshift(dRaw, 8)
			local dSigned = if dRaw >= 0x8000 then dRaw - 0x10000 else dRaw
			local twoWord = buffer.readu8(TWO_WORD_OP, op) ~= 0
			local aux = if twoWord then code[pc + 1] else 0
			local nxt = pc + (if twoWord then 2 else 1)
			nextPcOf[pc] = nxt

			local a = aRaw + REG_OFFSET
			local b = bRaw + REG_OFFSET
			local c = cRaw + REG_OFFSET
			local d = dSigned
			local k: any = nil
			local uvMut: boolean? = nil

			if op == LOP_LOADK then
				k = kVals[dRaw + 1]
			elseif op == LOP_LOADKX then
				k = kVals[aux + 1]
			elseif op == LOP_LOADB then
				b = bRaw
				c = cRaw
				if cRaw ~= 0 then
					jumpTargets[nxt + cRaw] = true
				end
			elseif op == LOP_GETUPVAL or op == LOP_SETUPVAL then
				local uvSlot = bRaw + 1
				b = if singleDirectUpval then 0 elseif multiUnboxedCount > 0 then -uvSlot else uvSlot
				uvMut = protoMut == nil or protoMut[uvSlot]
			elseif op == LOP_GETIMPORT then
				hasImport = true
				local resolved = kVals[dRaw + 1]
				if resolved ~= nil and canFoldStatic then
					k = unwrapDirectImport(resolved)
				else
					k = nil
				end
				d = dRaw + 1
			elseif op == LOP_GETGLOBAL or op == LOP_SETGLOBAL then
				k = kValues[aux + 1]
			elseif op == LOP_GETTABLEKS or op == LOP_SETTABLEKS or op == LOP_NAMECALL then
				k = kValues[aux + 1]
			elseif op == LOP_GETTABLEN or op == LOP_SETTABLEN then
				c = cRaw + 1
			elseif
				op == LOP_ADDK
				or op == LOP_SUBK
				or op == LOP_MULK
				or op == LOP_DIVK
				or op == LOP_MODK
				or op == LOP_POWK
				or op == LOP_IDIVK
				or op == LOP_ANDK
				or op == LOP_ORK
			then
				k = kVals[cRaw + 1]
			elseif op == LOP_SUBRK or op == LOP_DIVRK then
				k = kVals[bRaw + 1]
			elseif op == LOP_CALL or op == LOP_CALLFB then
				b = bRaw
				c = cRaw
				if cRaw == 0 then
					hasOpenTop = true
				end
			elseif op == LOP_RETURN then
				b = bRaw
				if fixedRetKindRaw ~= -1 then
					local thisKind = if bRaw == 1 then 0 elseif bRaw == 2 then 1 elseif bRaw == 3 then 2 else -1
					if thisKind == -1 or (fixedRetKindRaw ~= nil and fixedRetKindRaw ~= thisKind) then
						fixedRetKindRaw = -1
					else
						fixedRetKindRaw = thisKind
					end
				end
			elseif op == LOP_GETVARARGS then
				b = bRaw
				if bRaw == 0 then
					hasOpenTop = true
				end
			elseif op == LOP_PREPVARARGS then
				a = aRaw
			elseif op == LOP_NEWTABLE then
				b = bRaw
				d = aux
			elseif op == LOP_DUPTABLE then
				k = kVals[dRaw + 1]
			elseif op == LOP_SETLIST then
				c = cRaw
				d = aux
			elseif op == LOP_NEWCLOSURE then
				d = dRaw
				local cp = allProtos[childProtos[dRaw + 1] + 1]
				if cp ~= nil and cp.nups > 0 then
					jumpTargets[nxt + cp.nups] = true
				end
			elseif op == LOP_DUPCLOSURE then
				d = dRaw
				local cp = allProtos[kValues[dRaw + 1] + 1]
				if cp ~= nil and cp.nups > 0 then
					jumpTargets[nxt + cp.nups] = true
				end
			elseif op == LOP_CAPTURE then
				a = aRaw
				b = bRaw
				if aRaw == LCT_REF then
					hasOpenUvCap = true
				end
			elseif op == LOP_CMPPROTO then
				k = aux
				local ctgt = pc + 1 + dSigned
				jumpTargets[ctgt] = true
				if ctgt <= pc then
					hasBackJump = true
				end
			elseif op == LOP_JUMP or op == LOP_JUMPBACK or op == LOP_JUMPIF or op == LOP_JUMPIFNOT then
				local jtgt = nxt + dSigned
				jumpTargets[jtgt] = true
				if jtgt <= pc then
					hasBackJump = true
				end
				if op == LOP_JUMPBACK and jtgt >= 1 and jtgt < pc then
					hasWhile = true
					hasLoops = true
					if whileByHead[jtgt] ~= nil or dupWhileHead[jtgt] then
						whileByHead[jtgt] = nil
						dupWhileHead[jtgt] = true
					else
						whileByHead[jtgt] = {
							prepPc = jtgt,
							latchPc = pc,
							bodyStartPc = jtgt,
							afterLoopPc = nxt,
							kind = 5,
							a = 0,
							nvars = 0,
							canExit = true,
							singleStep = false,
							outerLoop = nil,
						}
					end
				end
			elseif op == LOP_JUMPX then
				local eRaw = bit32.rshift(insn, 8)
				local eSigned = if eRaw >= 0x800000 then eRaw - 0x1000000 else eRaw
				d = eSigned
				local xtgt = nxt + eSigned
				jumpTargets[xtgt] = true
				if xtgt <= pc then
					hasBackJump = true
				end
			elseif
				op == LOP_JUMPIFEQ
				or op == LOP_JUMPIFLE
				or op == LOP_JUMPIFLT
				or op == LOP_JUMPIFNOTEQ
				or op == LOP_JUMPIFNOTLE
				or op == LOP_JUMPIFNOTLT
			then
				c = aux + REG_OFFSET
				local ctgt = nxt - 1 + dSigned
				jumpTargets[ctgt] = true
				if ctgt <= pc then
					hasBackJump = true
				end
			elseif op == LOP_JUMPXEQKNIL or op == LOP_JUMPXEQKB or op == LOP_JUMPXEQKN or op == LOP_JUMPXEQKS then
				uvMut = bit32.btest(aux, 0x80000000)
				if op == LOP_JUMPXEQKNIL then
					k = nil
				elseif op == LOP_JUMPXEQKB then
					k = bit32.btest(aux, 1)
				else
					k = kVals[bit32.band(aux, 0xffffff) + 1]
				end
				local ctgt = nxt - 1 + dSigned
				jumpTargets[ctgt] = true
				if ctgt <= pc then
					hasBackJump = true
				end
			elseif
				op == LOP_FASTCALL
				or op == LOP_FASTCALL1
				or op == LOP_FASTCALL2
				or op == LOP_FASTCALL2K
				or op == LOP_FASTCALL3
			then
				a = aRaw
				c = cRaw
				d = aux
				local callPc = pc + 1 + cRaw
				jumpTargets[callPc] = true
				local callInsn = code[callPc]
				if type(callInsn) == "number" then
					local afterCallPc = callPc + (if bit32.band(callInsn, 0xff) == LOP_CALLFB then 2 else 1)
					jumpTargets[afterCallPc] = true
				end
			elseif op == LOP_FASTPCALL then
				a = aRaw
				b = bRaw
				c = cRaw
				local callPc = pc + 1 + cRaw
				jumpTargets[callPc] = true
				local callInsn = code[callPc]
				if type(callInsn) == "number" then
					local afterCallPc = callPc + (if bit32.band(callInsn, 0xff) == LOP_CALLFB then 2 else 1)
					jumpTargets[afterCallPc] = true
				end
			elseif op == LOP_FORNPREP then
				local afterLoop = nxt + dSigned
				local latchPc = afterLoop - 1
				jumpTargets[nxt] = true
				jumpTargets[afterLoop] = true
				if
					latchPc >= nxt
					and latchPc <= clen
					and bit32.band(code[latchPc], 0xff) == LOP_FORNLOOP
					and (
						if pdata ~= nil
							then pdata.ops[latchPc] == RuntimeEnv.VOP.FORNLOOP
							else Verifier.isSafeFornLoopRaw(code, clen, latchPc)
					)
				then
					local latchInsn = code[latchPc]
					local latchA = bit32.band(bit32.rshift(latchInsn, 8), 0xff)
					local latchDRaw = bit32.rshift(latchInsn, 16)
					local latchD = if latchDRaw >= 0x8000 then latchDRaw - 0x10000 else latchDRaw
					if latchA == aRaw and (latchPc + 1 + latchD) == nxt then
						hasLoops = true
						local span: LoopSpan = {
							prepPc = pc,
							latchPc = latchPc,
							bodyStartPc = nxt,
							afterLoopPc = afterLoop,
							kind = 1,
							a = a,
							nvars = 0,
							canExit = true,
							singleStep = false,
							outerLoop = nil,
						}
						loopByPrep[pc] = span
						loopByLatch[latchPc] = span
					end
				end
			elseif op == LOP_FORNLOOP then
				hasBackJump = true
				jumpTargets[nxt + dSigned] = true
			elseif op == LOP_FORGPREP_INEXT or op == LOP_FORGPREP_NEXT or op == LOP_FORGPREP then
				local latchPc = nxt + dSigned
				if latchPc <= pc then
					hasBackJump = true
				end
				jumpTargets[nxt] = true
				jumpTargets[latchPc] = true
				if latchPc >= nxt and latchPc <= clen and bit32.band(code[latchPc], 0xff) == LOP_FORGLOOP then
					local latchInsn = code[latchPc]
					local latchA = bit32.band(bit32.rshift(latchInsn, 8), 0xff)
					local latchDRaw = bit32.rshift(latchInsn, 16)
					local latchD = if latchDRaw >= 0x8000 then latchDRaw - 0x10000 else latchDRaw
					local latchAux = code[latchPc + 1]
					local nvars = bit32.band(latchAux, 0xff)
					local afterLoop = latchPc + 2
					jumpTargets[afterLoop] = true
					if latchA == aRaw and (latchPc + 1 + latchD) == nxt then
						hasLoops = true
						local kind = if op == LOP_FORGPREP_INEXT then 2 elseif op == LOP_FORGPREP_NEXT then 3 else 4
						local span: LoopSpan = {
							prepPc = pc,
							latchPc = latchPc,
							bodyStartPc = nxt,
							afterLoopPc = afterLoop,
							kind = kind,
							a = a,
							nvars = nvars,
							canExit = true,
							singleStep = false,
							outerLoop = nil,
						}
						loopByPrep[pc] = span
						loopByLatch[latchPc] = span
					end
				end
			elseif op == LOP_FORGLOOP then
				hasBackJump = true
				jumpTargets[pc + 1 + dSigned] = true
				jumpTargets[nxt] = true
			end

			insOp[pc] = op
			insA[pc] = a
			insB[pc] = b
			insC[pc] = c
			insD[pc] = d
			if k ~= nil then
				insK[pc] = k
			end
			if uvMut ~= nil then
				insUvMut[pc] = uvMut
			end
			pc = nxt
		end

		return npc, hasOpenUvCap, hasOpenTop, hasImport, hasLoops, hasWhile, hasBackJump, fixedRetKindRaw
	end

	local function analyzeLoopSpans(cs: any, npc: number, hasWhile: boolean)
		local insOp: { [number]: number }, insC: { [number]: number }, insD: { [number]: number } =
			cs.insOp, cs.insC, cs.insD
		local nextPcOf: { [number]: number }, pcList: { number } = cs.nextPcOf, cs.pcList
		local loopByPrep: { [number]: LoopSpan }, loopByLatch: { [number]: LoopSpan }, whileByHead: { [number]: LoopSpan } =
			cs.loopByPrep, cs.loopByLatch, cs.whileByHead
		local enclosingLoop: { [number]: LoopSpan? }, allSpans: { LoopSpan } = cs.enclosingLoop, cs.allSpans

		if hasWhile then
			for headPc, wsp in whileByHead do
				local reject = loopByPrep[headPc] ~= nil
					or loopByLatch[headPc] ~= nil
					or loopByLatch[wsp.latchPc] ~= nil
				if not reject then
					local a1, a2 = wsp.bodyStartPc, wsp.latchPc
					for _, fsp in loopByPrep do
						local b1, b2 = fsp.prepPc, fsp.latchPc
						if
							a1 == fsp.bodyStartPc
							or (not (a2 < b1 or b2 < a1) and not ((a1 <= b1 and b2 <= a2) or (b1 <= a1 and a2 <= b2)))
						then
							reject = true
							break
						end
					end
				end
				if not reject then
					local a1, a2 = wsp.bodyStartPc, wsp.latchPc
					for otherHead, osp in whileByHead do
						if otherHead ~= headPc then
							local b1, b2 = osp.bodyStartPc, osp.latchPc
							if
								not (a2 < b1 or b2 < a1)
								and not ((a1 <= b1 and b2 <= a2) or (b1 <= a1 and a2 <= b2))
							then
								reject = true
								break
							end
						end
					end
				end
				if reject then
					whileByHead[headPc] = nil
				else
					loopByLatch[wsp.latchPc] = wsp
				end
			end
		end

		if next(loopByPrep) ~= nil or (hasWhile and next(whileByHead) ~= nil) then
			for idx = 1, npc do
				local srcPc = pcList[idx]
				local iop = insOp[srcPc]
				local tgt: number? = nil
				if
					iop == LOP_JUMP
					or iop == LOP_JUMPBACK
					or iop == LOP_JUMPX
					or iop == LOP_JUMPIF
					or iop == LOP_JUMPIFNOT
					or iop == LOP_FORNPREP
					or iop == LOP_FORNLOOP
					or iop == LOP_FORGPREP_INEXT
					or iop == LOP_FORGPREP_NEXT
					or iop == LOP_FORGPREP
				then
					tgt = nextPcOf[srcPc] + insD[srcPc]
				elseif
					iop == LOP_JUMPIFEQ
					or iop == LOP_JUMPIFLE
					or iop == LOP_JUMPIFLT
					or iop == LOP_JUMPIFNOTEQ
					or iop == LOP_JUMPIFNOTLE
					or iop == LOP_JUMPIFNOTLT
					or iop == LOP_JUMPXEQKNIL
					or iop == LOP_JUMPXEQKB
					or iop == LOP_JUMPXEQKN
					or iop == LOP_JUMPXEQKS
					or iop == LOP_FORGLOOP
				then
					tgt = nextPcOf[srcPc] - 1 + insD[srcPc]
				elseif iop == LOP_LOADB and insC[srcPc] ~= 0 then
					tgt = nextPcOf[srcPc] + insC[srcPc]
				end
				if tgt ~= nil then
					for prepPc, span in loopByPrep do
						if
							srcPc ~= prepPc
							and (srcPc < span.bodyStartPc or srcPc > span.latchPc)
							and tgt >= span.bodyStartPc
							and tgt <= span.latchPc
						then
							loopByPrep[prepPc] = nil
							loopByLatch[span.latchPc] = nil
						end
					end
					if hasWhile then
						for headPc, span in whileByHead do
							if
								(srcPc < span.bodyStartPc or srcPc > span.latchPc)
								and tgt > span.bodyStartPc
								and tgt <= span.latchPc
							then
								whileByHead[headPc] = nil
								loopByLatch[span.latchPc] = nil
							end
						end
					end
				end
			end
		end

		for _, span in loopByPrep do
			allSpans[#allSpans + 1] = span
		end
		if hasWhile then
			for _, span in whileByHead do
				allSpans[#allSpans + 1] = span
			end
		end
		for _, span in allSpans do
			local bStart, lPc = span.bodyStartPc, span.latchPc
			local canExit = span.kind == 5
			local singleStep = span.kind ~= 5 and (lPc - bStart) <= CHAIN_LIMIT
			for p = bStart, lPc - 1 do
				local prev = enclosingLoop[p]
				if prev == nil or (lPc - bStart) < (prev.latchPc - prev.bodyStartPc) then
					enclosingLoop[p] = span
				end
				if span.kind ~= 5 then
					local iop = insOp[p]
					if iop ~= nil then
						if iop == LOP_RETURN then
							canExit = true
							singleStep = false
						elseif
							iop == LOP_CALL
							or iop == LOP_CALLFB
							or iop == LOP_FASTCALL
							or iop == LOP_FASTCALL1
							or iop == LOP_FASTCALL2
							or iop == LOP_FASTCALL2K
							or iop == LOP_FASTCALL3
							or iop == LOP_FASTPCALL
							or iop == LOP_FORNPREP
							or iop == LOP_FORGPREP_INEXT
							or iop == LOP_FORGPREP_NEXT
							or iop == LOP_FORGPREP
							or iop == LOP_NEWCLOSURE
							or iop == LOP_DUPCLOSURE
							or iop == LOP_CMPPROTO
						then
							singleStep = false
						elseif
							iop == LOP_JUMP
							or iop == LOP_JUMPBACK
							or iop == LOP_JUMPX
							or iop == LOP_JUMPIF
							or iop == LOP_JUMPIFNOT
						then
							local tgt = nextPcOf[p] + insD[p]
							if tgt < bStart or tgt > lPc then
								canExit = true
								singleStep = false
							elseif tgt <= p then
								singleStep = false
							end
						elseif
							iop == LOP_JUMPIFEQ
							or iop == LOP_JUMPIFLE
							or iop == LOP_JUMPIFLT
							or iop == LOP_JUMPIFNOTEQ
							or iop == LOP_JUMPIFNOTLE
							or iop == LOP_JUMPIFNOTLT
							or iop == LOP_JUMPXEQKNIL
							or iop == LOP_JUMPXEQKB
							or iop == LOP_JUMPXEQKN
							or iop == LOP_JUMPXEQKS
						then
							local tgt = nextPcOf[p] - 1 + insD[p]
							if tgt < bStart or tgt > lPc then
								canExit = true
								singleStep = false
							elseif tgt <= p then
								singleStep = false
							end
						elseif iop == LOP_LOADB and insC[p] ~= 0 then
							local tgt = nextPcOf[p] + insC[p]
							if tgt < bStart or tgt > lPc then
								canExit = true
								singleStep = false
							elseif tgt <= p then
								singleStep = false
							end
						end
					end
				end
			end
			span.canExit = canExit
			span.singleStep = singleStep and not canExit
		end
		if #allSpans > 1 then
			for _, span in allSpans do
				local best: LoopSpan? = nil
				local bestLen = 1e9
				for _, cand in allSpans do
					if cand ~= span and cand.bodyStartPc <= span.bodyStartPc and cand.latchPc >= span.latchPc then
						local cLen = cand.latchPc - cand.bodyStartPc
						if cLen < bestLen then
							bestLen = cLen
							best = cand
						end
					end
				end
				span.outerLoop = best
			end
		end
	end

	local function compilePass2(
		cs: any,
		npc: number,
		clen: number,
		hasLoops: boolean,
		hasWhile: boolean,
		hasImport: boolean,
		canFoldStatic: boolean,
		fastTableWrite: boolean,
		fixedRetOne: boolean,
		hasOpenUvCap: boolean
	)
		local insOp: { [number]: number }, insA: { [number]: number }, insB: { [number]: number }, insC: { [number]: number }, insD: { [number]: number }, insK: { [number]: any } =
			cs.insOp, cs.insA, cs.insB, cs.insC, cs.insD, cs.insK
		local nextPcOf: { [number]: number }, jumpTargets: { [number]: boolean }, pcList: { number } =
			cs.nextPcOf, cs.jumpTargets, cs.pcList
		local loopByPrep: { [number]: LoopSpan }, loopByLatch: { [number]: LoopSpan }, whileByHead: { [number]: LoopSpan } =
			cs.loopByPrep, cs.loopByLatch, cs.whileByHead
		local enclosingLoop: { [number]: LoopSpan? }, staticCalleeAtCall: { [number]: any }, regStatic: { [number]: any } =
			cs.enclosingLoop, cs.staticCallee, cs.regStatic
		local compiledOps: { [number]: Handler }, chainDepth: { [number]: number }, noTrampolineAt: { [number]: boolean }, fusedTail: { [number]: boolean }, fusedHead: { [number]: boolean } =
			cs.compiledOps, cs.chainDepth, cs.noTrampolineAt, cs.fusedTail, cs.fusedHead
		local pendingLinks: { { targetPc: number, linkFn: (Handler) -> () } } = cs.pendingLinks
		local sc1, sc2, sc3 = cs.i1, cs.i2, cs.i3

		if canFoldStatic and hasImport then
			local dcResRef, dcYldRef, dcCrtRef =
				DirectCallFast.dcResume, DirectCallFast.dcYield, DirectCallFast.dcCreate
			for idx = 1, npc do
				local p = pcList[idx]
				if jumpTargets[p] or loopByPrep[p] ~= nil or loopByLatch[p] ~= nil or whileByHead[p] ~= nil then
					table.clear(regStatic)
				end
				local iop = insOp[p]
				if iop == LOP_GETIMPORT and insK[p] ~= nil then
					regStatic[insA[p]] = insK[p]
				elseif iop == LOP_MOVE then
					regStatic[insA[p]] = regStatic[insB[p]]
				elseif iop == LOP_CALL or iop == LOP_CALLFB then
					local sc = regStatic[insA[p]]
					if
						sc == directPcall
						or sc == directXpcall
						or (
							sc ~= nil
							and (sc == dcResRef or sc == dcYldRef or sc == dcCrtRef or DirectCallFast.isPureHostC(sc))
						)
					then
						staticCalleeAtCall[p] = sc
					end
					table.clear(regStatic)
				elseif
					iop == LOP_NAMECALL
					or iop == LOP_GETVARARGS
					or iop == LOP_FORNPREP
					or iop == LOP_FORNLOOP
					or iop == LOP_FORGPREP
					or iop == LOP_FORGPREP_INEXT
					or iop == LOP_FORGPREP_NEXT
					or iop == LOP_FORGLOOP
					or iop == LOP_FASTCALL
					or iop == LOP_FASTCALL1
					or iop == LOP_FASTCALL2
					or iop == LOP_FASTCALL2K
					or iop == LOP_FASTCALL3
					or iop == LOP_FASTPCALL
				then
					table.clear(regStatic)
				else
					regStatic[insA[p]] = nil
				end
			end
		end

		local i = npc
		while i >= 1 do
			local atPc = pcList[i]
			local fused = false

			-- Attempt general 3-op call-sequence fusion: GETIMPORT(const fn) + arg1 + CALL.
			if hasImport and i + 2 <= npc then
				local op1 = insOp[atPc]
				if op1 == LOP_GETIMPORT and insK[atPc] ~= nil then
					local p2 = pcList[i + 1]
					local p3 = pcList[i + 2]
					local op2, op3 = insOp[p2], insOp[p3]
					if
						(op3 == LOP_CALL or op3 == LOP_CALLFB)
						and (staticCalleeAtCall[p3] == nil or DirectCallFast.isPureHostC(staticCalleeAtCall[p3]))
						and not jumpTargets[p2]
						and not jumpTargets[p3]
						and loopByPrep[atPc] == nil
						and loopByPrep[p2] == nil
						and loopByPrep[p3] == nil
						and loopByLatch[atPc] == nil
						and loopByLatch[p2] == nil
						and loopByLatch[p3] == nil
						and enclosingLoop[atPc] == enclosingLoop[p2]
						and enclosingLoop[atPc] == enclosingLoop[p3]
					then
						local l1 = fastLine(atPc)
						local crossLine = (not NON_THROWING_OPS[op2] and fastLine(p2) ~= l1) or fastLine(p3) ~= l1
						if not crossLine then
							local p4 = nextPcOf[p3]
							local enc = enclosingLoop[atPc]
							local p4IsLatch = enc ~= nil and p4 == enc.latchPc
							local onNext: Handler = nil :: any
							local chainNext = false
							local patchNext = false
							if not p4IsLatch and p4 <= clen then
								onNext, chainNext, patchNext = resolveEdge(p3, p4, true)
							end
							local tripleH, linker, nt = DirectBlocks.tryFuseTriple(
								fillScratch(sc1, atPc),
								fillScratch(sc2, p2),
								fillScratch(sc3, p3),
								chainNext,
								p4IsLatch,
								onNext
							)
							if tripleH ~= nil then
								regMeta(tripleH, atPc)
								if patchNext then
									linkLater(p4, function(h: Handler)
										onNext = h
										linker(onNext, onNext)
									end)
								end
								compiledOps[atPc] = tripleH
								fusedHead[atPc] = true
								fusedHead[p2] = nil
								if fusedHead[p3] then
									fusedHead[p3] = nil
									fusedTail[p4] = nil
								end
								fusedTail[p2] = true
								fusedTail[p3] = true
								if nt then
									noTrampolineAt[atPc] = true
								end
								chainDepth[atPc] = if p4IsLatch
									then 0
									elseif chainNext then (chainDepth[p4] or 0) + 1
									else 0
								fused = true
							end
						end
					end
				end
			end

			-- Attempt general 3-op vararg table pack fusion: NEWTABLE(0,0) + GETVARARGS(0) + SETLIST(0,1) (`{ ... }`).
			if not fused and i + 2 <= npc and insOp[atPc] == LOP_NEWTABLE and insB[atPc] == 0 and insD[atPc] == 0 then
				local p2 = pcList[i + 1]
				local p3 = pcList[i + 2]
				if
					insOp[p2] == LOP_GETVARARGS
					and insB[p2] == 0
					and insOp[p3] == LOP_SETLIST
					and insA[p3] == insA[atPc]
					and insB[p3] == insA[p2]
					and insC[p3] == 0
					and insD[p3] == 1
					and not jumpTargets[p2]
					and not jumpTargets[p3]
					and (
						not hasLoops
						or (
							loopByPrep[atPc] == nil
							and loopByPrep[p2] == nil
							and loopByPrep[p3] == nil
							and loopByLatch[atPc] == nil
							and loopByLatch[p2] == nil
							and loopByLatch[p3] == nil
							and enclosingLoop[atPc] == enclosingLoop[p2]
							and enclosingLoop[atPc] == enclosingLoop[p3]
						)
					)
				then
					local p4 = nextPcOf[p3]
					local gA = insA[p2]
					local p4Op = if p4 <= clen then insOp[p4] else -1
					local gADead = (
						p4Op == LOP_LOADN
						or p4Op == LOP_LOADK
						or p4Op == LOP_LOADKX
						or p4Op == LOP_LOADNIL
						or p4Op == LOP_LOADB
					) and insA[p4] == gA
					if gADead then
						local tblA = insA[atPc]
						local enc = if hasLoops then enclosingLoop[atPc] else nil
						local p4IsLatch = enc ~= nil and p4 == enc.latchPc
						local onNext: Handler = nil :: any
						local chainNext = false
						local patchNext = false
						if not p4IsLatch and p4 <= clen then
							onNext, chainNext, patchNext = resolveEdge(p3, p4, true)
						end
						local nextCont: Handler = if p4IsLatch
							then LATCH_HANDLER
							elseif chainNext then onNext
							else function(_stack: Registers): Handler?
								return onNext
							end
						if patchNext then
							linkLater(p4, function(h: Handler)
								onNext = h
							end)
						end
						local packH: Handler = function(stack: Registers): Handler?
							local nv = stack[3] :: number
							stack[tblA] = if nv > 0 then table.clone(stack[2] :: { any }) else {}
							return nextCont(stack)
						end
						compiledOps[atPc] = packH
						fusedHead[atPc] = true
						fusedHead[p2] = nil
						if fusedHead[p3] then
							fusedHead[p3] = nil
							fusedTail[p4] = nil
						end
						fusedTail[p2] = true
						fusedTail[p3] = true
						if p4IsLatch or chainNext then
							noTrampolineAt[atPc] = true
						end
						chainDepth[atPc] = if p4IsLatch then 0 elseif chainNext then (chainDepth[p4] or 0) + 1 else 0
						fused = true
					end
				end
			end

			-- Attempt general pair fusion (atPc, nextPc).
			if not fused and i < npc then
				local p2 = pcList[i + 1]
				if
					not jumpTargets[p2]
					and not fusedHead[p2]
					and (
						not hasLoops
						or (
							loopByPrep[atPc] == nil
							and loopByPrep[p2] == nil
							and loopByLatch[atPc] == nil
							and loopByLatch[p2] == nil
							and enclosingLoop[atPc] == enclosingLoop[p2]
						)
					)
				then
					local op1, op2 = insOp[atPc], insOp[p2]
					local unsafeEnvWrite = not fastTableWrite
						and (
							op1 == LOP_SETTABLE
							or op1 == LOP_SETTABLEKS
							or op2 == LOP_SETTABLE
							or op2 == LOP_SETTABLEKS
						)
					local prevOwnsCall = (op1 == LOP_CALL or op1 == LOP_CALLFB)
						and i > 1
						and not jumpTargets[atPc]
						and insOp[pcList[i - 1]] == LOP_NAMECALL
						and insA[pcList[i - 1]] == insA[atPc]
					if
						not unsafeEnvWrite
						and not NO_FUSE_OPS[op1]
						and not NO_FUSE_OPS[op2]
						and not prevOwnsCall
						and (not hasImport or (staticCalleeAtCall[atPc] == nil and (staticCalleeAtCall[p2] == nil or (op1 == LOP_GETIMPORT and DirectCallFast.isPureHostC(
							staticCalleeAtCall[p2]
						)))))
						and (NON_THROWING_OPS[op1] or NON_THROWING_OPS[op2] or fastLine(atPc) == fastLine(p2))
					then
						local p3 = nextPcOf[p2]
						local enc = if hasLoops then enclosingLoop[atPc] else nil
						local p3IsLatch = enc ~= nil
							and (
								p3 == enc.latchPc or (insOp[p3] == LOP_JUMP and nextPcOf[p3] + insD[p3] == enc.latchPc)
							)
						local onNext: Handler = nil :: any
						local chainNext = false
						local patchNext = false
						if not p3IsLatch and p3 <= clen then
							onNext, chainNext, patchNext = resolveEdge(p2, p3, true)
						end
						local onTarget: Handler = nil :: any
						local chainTgt = false
						local patchTgt = false
						local tgtPc = -1
						if op2 == LOP_JUMPIF or op2 == LOP_JUMPIFNOT then
							tgtPc = p3 + insD[p2]
						elseif
							op2 == LOP_JUMPIFEQ
							or op2 == LOP_JUMPIFLE
							or op2 == LOP_JUMPIFLT
							or op2 == LOP_JUMPIFNOTEQ
							or op2 == LOP_JUMPIFNOTLE
							or op2 == LOP_JUMPIFNOTLT
							or op2 == LOP_JUMPXEQKNIL
							or op2 == LOP_JUMPXEQKB
							or op2 == LOP_JUMPXEQKN
							or op2 == LOP_JUMPXEQKS
						then
							tgtPc = p3 - 1 + insD[p2]
						end
						if tgtPc >= 1 then
							onTarget, chainTgt, patchTgt = resolveEdge(p2, tgtPc, true)
						end
						local mode = (if chainNext then 1 else 0) + (if chainTgt then 2 else 0)
						local fusedH, linker, consumed, nt = tryFusePair(
							fillScratch(sc1, atPc),
							fillScratch(sc2, p2),
							mode,
							p3IsLatch,
							onNext,
							onTarget,
							fixedRetOne,
							hasOpenUvCap
						)
						if fusedH ~= nil and consumed == 2 then
							if not (NON_THROWING_OPS[op1] and NON_THROWING_OPS[op2]) then
								regMeta(fusedH, if NON_THROWING_OPS[op1] then p2 else atPc)
							end
							if patchNext then
								linkLater(p3, function(h: Handler)
									onNext = h
									linker(onNext, onTarget)
								end)
							end
							if patchTgt then
								linkLater(tgtPc, function(h: Handler)
									onTarget = h
									linker(onNext, onTarget)
								end)
							end
							compiledOps[atPc] = fusedH
							fusedHead[atPc] = true
							fusedTail[p2] = true
							if nt then
								noTrampolineAt[atPc] = true
							end
							local nDepth = if p3IsLatch then 0 elseif chainNext then (chainDepth[p3] or 0) + 1 else 0
							local tDepth = if chainTgt then (chainDepth[tgtPc] or 0) + 1 else 0
							chainDepth[atPc] = if tDepth > nDepth then tDepth else nDepth
							fused = true
						end
					end
				end
			end

			if not fused then
				-- Elide dead folded GETIMPORT whose target register is immediately overwritten by a DirectCallFast CALL.
				local elided = false
				if
					hasImport
					and insOp[atPc] == LOP_GETIMPORT
					and insK[atPc] ~= nil
					and (not hasLoops or (loopByPrep[atPc] == nil and loopByLatch[atPc] == nil))
				then
					local regA = insA[atPc]
					local encA = if hasLoops then enclosingLoop[atPc] else nil
					local maxK = if i + 8 < npc then i + 8 else npc
					for k = i + 1, maxK do
						local pk = pcList[k]
						if
							jumpTargets[pk]
							or (
								hasLoops
								and (enclosingLoop[pk] ~= encA or loopByPrep[pk] ~= nil or loopByLatch[pk] ~= nil)
							)
						then
							break
						end
						local opk = insOp[pk]
						if (opk == LOP_CALL or opk == LOP_CALLFB) and insA[pk] == regA then
							local sc = staticCalleeAtCall[pk]
							if sc ~= nil and not fusedHead[pk] and not fusedTail[pk] then
								local nargs = insB[pk] - 1
								local nrets = insC[pk] - 1
								local nextAfterCall = nextPcOf[pk]
								local nextOpAfter = if nextAfterCall <= clen then insOp[nextAfterCall] else -1
								local regADeadAfter = nrets >= 1
									or (encA ~= nil and nextAfterCall == encA.latchPc)
									or ((nextOpAfter == LOP_GETIMPORT or nextOpAfter == LOP_GETUPVAL or nextOpAfter == LOP_LOADN or nextOpAfter == LOP_LOADK or nextOpAfter == LOP_LOADNIL) and insA[nextAfterCall] == regA)
									or (nextOpAfter == LOP_RETURN and insB[nextAfterCall] == 1)
								if
									(sc == directPcall and nrets >= 1 and nrets <= 4 and nargs >= 1 and nargs <= 3)
									or (sc == directXpcall and nrets == 2 and nargs >= 2 and nargs <= 3)
									or (sc == DirectCallFast.dcResume and nrets == 2 and nargs >= 1 and nargs <= 2)
									or (sc == DirectCallFast.dcCreate and nargs == 1 and nrets == 1)
									or (sc == DirectCallFast.dcYield and nargs == 1 and (nrets == 1 or (nrets == 0 and regADeadAfter)))
									or (
										DirectCallFast.isPureHostC(sc)
										and regADeadAfter
										and nargs >= 0
										and nargs <= 4
										and nrets >= 0
										and nrets <= 3
										and not (nrets ~= 1 and nargs == 0)
									)
								then
									local nxtPc = nextPcOf[atPc]
									local nxtH = compiledOps[nxtPc]
									if nxtH ~= nil and not fusedTail[nxtPc] then
										compiledOps[atPc] = nxtH
										chainDepth[atPc] = chainDepth[nxtPc] or 0
										noTrampolineAt[atPc] = noTrampolineAt[nxtPc]
										elided = true
									end
								end
							end
							break
						elseif
							(
								opk == LOP_MOVE
								or opk == LOP_LOADN
								or opk == LOP_LOADK
								or opk == LOP_LOADB
								or opk == LOP_LOADNIL
								or opk == LOP_DUPCLOSURE
								or opk == LOP_GETUPVAL
								or opk == LOP_ADD
								or opk == LOP_SUB
								or opk == LOP_MUL
								or opk == LOP_DIV
								or opk == LOP_ADDK
								or opk == LOP_SUBK
								or opk == LOP_MULK
								or opk == LOP_DIVK
								or opk == LOP_MODK
								or opk == LOP_IDIVK
								or opk == LOP_MINUS
								or opk == LOP_NOT
								or opk == LOP_LENGTH
								or opk == LOP_GETTABLE
								or opk == LOP_GETTABLEKS
								or opk == LOP_GETTABLEN
							)
							and insA[pk] > regA
							and insB[pk] ~= regA
							and insC[pk] ~= regA
						then
							-- Safe argument setup instruction; continue scan to CALL.
						else
							break
						end
					end
				end
				if not elided then
					local latchSpan = if hasLoops then loopByLatch[atPc] else nil
					if latchSpan ~= nil and latchSpan.kind ~= 5 and loopByPrep[latchSpan.prepPc] == latchSpan then
						compiledOps[atPc] = LATCH_HANDLER
						chainDepth[atPc] = 0
						noTrampolineAt[atPc] = true
					else
						local h, d = compileSingle(atPc)
						compiledOps[atPc] = h
						chainDepth[atPc] = d
						if not noTrampolineAt[atPc] then
							local sop = insOp[atPc]
							local sEnc = if hasLoops then enclosingLoop[atPc] else nil
							local sNext = nextPcOf[atPc]
							local sIsLatch = sEnc ~= nil
								and (
									sNext == sEnc.latchPc
									or (insOp[sNext] == LOP_JUMP and nextPcOf[sNext] + insD[sNext] == sEnc.latchPc)
								)
							if sop == LOP_RETURN then
								noTrampolineAt[atPc] = true
							elseif STRAIGHT_LINE_OPS[sop] then
								if d > 0 or sIsLatch then
									noTrampolineAt[atPc] = true
								end
							elseif sop == LOP_JUMP or sop == LOP_JUMPX then
								local tgt = sNext + insD[atPc]
								if
									d > 0
									or (tgt > atPc and noTrampolineAt[tgt] == true)
									or (
										sEnc ~= nil
										and (
											tgt == sEnc.latchPc
											or tgt < sEnc.bodyStartPc
											or tgt > sEnc.latchPc
											or (sEnc.kind == 5 and tgt == sEnc.bodyStartPc and atPc > sEnc.bodyStartPc)
										)
									)
								then
									noTrampolineAt[atPc] = true
								end
							elseif
								sop == LOP_JUMPIF
								or sop == LOP_JUMPIFNOT
								or sop == LOP_JUMPIFEQ
								or sop == LOP_JUMPIFLE
								or sop == LOP_JUMPIFLT
								or sop == LOP_JUMPIFNOTEQ
								or sop == LOP_JUMPIFNOTLE
								or sop == LOP_JUMPIFNOTLT
								or sop == LOP_JUMPXEQKNIL
								or sop == LOP_JUMPXEQKB
								or sop == LOP_JUMPXEQKN
								or sop == LOP_JUMPXEQKS
							then
								local isOneW = sop == LOP_JUMPIF or sop == LOP_JUMPIFNOT
								local tgt = (if isOneW then nextPcOf[atPc] else nextPcOf[atPc] - 1) + insD[atPc]
								local tgtDirect = (
									sEnc ~= nil
									and (tgt == sEnc.latchPc or tgt < sEnc.bodyStartPc or tgt > sEnc.latchPc)
								)
									or (tgt > atPc and compiledOps[tgt] ~= nil and (chainDepth[tgt] or 0) < CHAIN_LIMIT)
								local nxtDirect = sIsLatch
									or (
										nextPcOf[atPc] <= clen
										and compiledOps[nextPcOf[atPc]] ~= nil
										and (chainDepth[nextPcOf[atPc]] or 0) < CHAIN_LIMIT
									)
								if tgtDirect and nxtDirect then
									noTrampolineAt[atPc] = true
								end
							end
						end
					end
				end
			end
			if hasWhile then
				local wspan = whileByHead[atPc]
				if wspan ~= nil then
					DirectProtoHelpers.compileWhileHeader(atPc, wspan)
				end
			end
			i -= 1
		end

		-- Patch all backward/deferred links.
		for _, entry in pendingLinks do
			local target = compiledOps[entry.targetPc]
			if target ~= nil then
				entry.linkFn(target)
			end
		end
	end

	compileDirectProto = function(ctx: ModuleContext, proto: Proto, env: { [any]: any }): DirectCompiledProto
		local allProtos = ctx.protos
		local pdata: PredecodedProto? = ctx.predecoded[proto.id + 1]
		local code = proto.code
		local clen = #code
		local kValues = proto.kValues
		local kVals = if pdata ~= nil
			then pdata.kVals
			elseif #kValues == 0 then kValues
			else Verifier.resolveDirectConstants(proto, env, ctx.safeRootsMask)
		local childProtos = proto.p
		local compiledEpoch = ctx.policyEpoch
		ERR_META.shortSrc[proto] = ctx.shortSrc
		local isCleanEnv = cleanVmEnvs[env] == true
		local modInfo = analyzeModule(ctx)
		-- Skip sibling-env scan when ctx owns its freshly created environment.
		local hasSiblingEnvCtx = false
		local envExternallyImmutable = ctx.ownsEnv or table.isfrozen(env)
		local isPureCleanEnv = isCleanEnv
		if not ctx.ownsEnv then
			local envGrp = envContexts[env]
			if envGrp ~= nil then
				for otherCtx in envGrp do
					if otherCtx ~= ctx then
						hasSiblingEnvCtx = true
						break
					end
				end
			end
			isPureCleanEnv = isCleanEnv and RuntimeEnv.isPureEnvMt(env)
		end
		local envEffectivelyImmutable = envExternallyImmutable
			or (
				isPureCleanEnv
				and not (ctx :: any).directEnvEscaped
				and not hasSiblingEnvCtx
				and not modInfo.usesUnderscoreG
				and not modInfo.readsNonStdGlobal
			)
		local needsEntryRootCheck = not envExternallyImmutable and envEffectivelyImmutable
		local entryRootChecks: { { key: string, val: any } }? = nil
		if needsEntryRootCheck then
			local checks: { { key: string, val: any } } = {}
			for _, rn in modInfo.usedStdRoots do
				checks[#checks + 1] = { key = rn, val = rawget(env, rn) }
			end
			entryRootChecks = checks
		end
		local fastTableWrite = isCleanEnv
			and envEffectivelyImmutable
			and not modInfo.usesUnderscoreG
			and not hasSiblingEnvCtx
		local canFoldStatic = fastTableWrite and not modInfo.mutatesStdRoot
		local mutMap = RuntimeEnv.computeModuleUpvalMutability(ctx)
		local protoMut = mutMap[proto.id + 1]
		local singleBoxedUpval = proto.nups == 1 and (protoMut == nil or protoMut[1] == true)
		local singleUnboxedUpval = proto.nups == 1 and not singleBoxedUpval and not modInfo.selfCapturedProtos[proto.id]
		local singleDirectUpval = singleBoxedUpval or singleUnboxedUpval
		local multiUnboxedCount = 0
		if
			not proto.isvararg
			and (proto.nups == 2 or proto.nups == 3)
			and protoMut ~= nil
			and not modInfo.selfCapturedProtos[proto.id]
			and not protoMut[1]
			and not protoMut[2]
			and (proto.nups == 2 or not protoMut[3])
		then
			multiUnboxedCount = proto.nups
		end

		local usingPool = not COMPILE_POOL.inUse
		local cs: any
		if usingPool then
			COMPILE_POOL.inUse = true
			cs = COMPILE_POOL
		else
			cs = newCompilePool()
		end

		local npc, hasOpenUvCap, hasOpenTop, hasImport, hasLoops, hasWhile, hasBackJump, fixedRetKindRaw = decodePass1(
			cs,
			code,
			clen,
			kVals,
			kValues,
			pdata,
			childProtos,
			allProtos,
			protoMut,
			canFoldStatic,
			singleDirectUpval,
			multiUnboxedCount
		)

		local fixedRetKind = fixedRetKindRaw or -1
		local fixedRetOne = fixedRetKind == 1
		local jumpTargets: { [number]: boolean } = cs.jumpTargets
		local needsZero = if pdata ~= nil
			then pdata.needsZero
			else Verifier.computeNeedsZeroForDirect(
				code,
				clen,
				proto.numparams,
				proto.maxstacksize,
				hasOpenTop,
				jumpTargets,
				not hasBackJump
			)
		jumpTargets[1] = true

		if hasLoops then
			analyzeLoopSpans(cs, npc, hasWhile)
		end

		cs.ctx, cs.proto, cs.env, cs.pdata = ctx, proto, env, pdata
		cs.code, cs.clen, cs.kVals, cs.kValues, cs.childProtos, cs.allProtos =
			code, clen, kVals, kValues, childProtos, allProtos
		cs.compiledEpoch, cs.isCleanEnv, cs.isPureCleanEnv, cs.envExternallyImmutable =
			compiledEpoch, isCleanEnv, isPureCleanEnv, envExternallyImmutable
		cs.fastTableWrite, cs.canFoldStatic, cs.modInfo, cs.mutMap = fastTableWrite, canFoldStatic, modInfo, mutMap
		cs.fixedRetKind, cs.singleBoxedUpval, cs.singleUnboxedUpval, cs.singleDirectUpval, cs.multiUnboxedCount =
			fixedRetKind, singleBoxedUpval, singleUnboxedUpval, singleDirectUpval, multiUnboxedCount
		cs.lineLoaded, cs.lineArr, cs.absLineArr, cs.lineGap, cs.lineLen = false, nil, nil, 0, 0
		local prevCs = activeCs
		activeCs = cs

		compilePass2(
			cs,
			npc,
			clen,
			hasLoops,
			hasWhile,
			hasImport,
			canFoldStatic,
			fastTableWrite,
			fixedRetOne,
			hasOpenUvCap
		)
		activeCs = prevCs

		local compiledOps: { [number]: Handler } = cs.compiledOps
		local pcList: { number } = cs.pcList
		local allSpans: { LoopSpan } = cs.allSpans
		local pendingLinks: { { targetPc: number, linkFn: (Handler) -> () } } = cs.pendingLinks
		local noTrampolineAt: { [number]: boolean } = cs.noTrampolineAt
		local fusedTail: { [number]: boolean } = cs.fusedTail
		local fusedHead: { [number]: boolean } = cs.fusedHead
		local entryHandler = compiledOps[1]
		local maxstacksize = proto.maxstacksize
		local totalSlots = maxstacksize + REG_OFFSET
		local numparams = proto.numparams
		local isvararg = proto.isvararg
		local entrySingleShot = #allSpans == 0 and #pendingLinks == 0
		if entrySingleShot then
			for idx = 1, npc do
				local p = pcList[idx]
				if compiledOps[p] ~= nil and not fusedTail[p] and not noTrampolineAt[p] then
					entrySingleShot = false
					break
				end
			end
		end
		if usingPool then
			local insK, insUvMut, chainDepth = cs.insK, cs.insUvMut, cs.chainDepth
			if npc <= 32 then
				for j = 1, npc do
					local p = pcList[j]
					insK[p] = nil
					insUvMut[p] = nil
					jumpTargets[p] = nil
					compiledOps[p] = nil :: any
					chainDepth[p] = nil :: any
					noTrampolineAt[p] = nil
					fusedTail[p] = nil
					fusedHead[p] = nil
					pcList[j] = nil :: any
				end
				jumpTargets[clen + 1] = nil
			else
				table.clear(insK)
				table.clear(insUvMut)
				table.clear(jumpTargets)
				table.clear(pcList)
				table.clear(compiledOps)
				table.clear(chainDepth)
				if next(noTrampolineAt) ~= nil then
					table.clear(noTrampolineAt)
				end
				if next(fusedTail) ~= nil then
					table.clear(fusedTail)
				end
				if next(fusedHead) ~= nil then
					table.clear(fusedHead)
				end
			end
			if hasLoops then
				local loopByPrep, loopByLatch, enclosingLoop = cs.loopByPrep, cs.loopByLatch, cs.enclosingLoop
				if #allSpans == 1 and not hasWhile then
					local sp = allSpans[1]
					allSpans[1] = nil :: any
					loopByPrep[sp.prepPc] = nil
					loopByLatch[sp.latchPc] = nil
					for p = sp.bodyStartPc, sp.latchPc - 1 do
						enclosingLoop[p] = nil
					end
				else
					if #allSpans > 0 then
						table.clear(allSpans)
						table.clear(enclosingLoop)
					end
					if next(loopByPrep) ~= nil then
						table.clear(loopByPrep)
					end
					if next(loopByLatch) ~= nil then
						table.clear(loopByLatch)
					end
					if hasWhile then
						if next(cs.whileByHead) ~= nil then
							table.clear(cs.whileByHead)
						end
						if next(cs.dupWhileHead) ~= nil then
							table.clear(cs.dupWhileHead)
						end
					end
				end
			end
			if hasImport then
				if next(cs.staticCallee) ~= nil then
					table.clear(cs.staticCallee)
				end
				if next(cs.regStatic) ~= nil then
					table.clear(cs.regStatic)
				end
			end
			if #pendingLinks > 0 then
				table.clear(pendingLinks)
			end
			cs.ctx, cs.proto, cs.env, cs.pdata, cs.code, cs.kVals, cs.kValues = nil, nil, nil, nil, nil, nil, nil
			cs.childProtos, cs.allProtos, cs.modInfo, cs.mutMap, cs.lineArr, cs.absLineArr =
				nil, nil, nil, nil, nil, nil
			COMPILE_POOL.i1.k, COMPILE_POOL.i2.k, COMPILE_POOL.i3.k = nil, nil, nil
			COMPILE_POOL.inUse = false
		end

		local makeClosure = DirectProtoHelpers.buildMakeClosure(
			ctx,
			proto,
			pdata,
			protoMut,
			env,
			compiledEpoch,
			entryHandler,
			totalSlots,
			numparams,
			isvararg,
			fixedRetKind,
			hasOpenUvCap,
			needsZero,
			singleDirectUpval,
			multiUnboxedCount,
			entrySingleShot,
			needsEntryRootCheck,
			entryRootChecks
		)

		return {
			epoch = compiledEpoch,
			env = env,
			entry = entryHandler,
			proto = proto,
			pdata = pdata,
			maxstacksize = maxstacksize,
			numparams = numparams,
			isvararg = isvararg,
			needsZero = needsZero,
			fixedRetKind = fixedRetKind,
			multiUnboxed = multiUnboxedCount,
			makeClosure = makeClosure,
		}
	end

	DirectProtoHelpers.compileWhileHeader = function(atPc: number, wspan: LoopSpan)
		local cs = activeCs
		local insOp: { [number]: number }, insA: { [number]: number }, insB: { [number]: number }, insC: { [number]: number }, insD: { [number]: number }, insK: { [number]: any }, insUvMut: { [number]: boolean? } =
			cs.insOp, cs.insA, cs.insB, cs.insC, cs.insD, cs.insK, cs.insUvMut
		local nextPcOf: { [number]: number }, jumpTargets: { [number]: boolean }, compiledOps: { [number]: Handler }, chainDepth: { [number]: number } =
			cs.nextPcOf, cs.jumpTargets, cs.compiledOps, cs.chainDepth
		local noTrampolineAt: { [number]: boolean }, fusedTail: { [number]: boolean }, whileByHead: { [number]: LoopSpan } =
			cs.noTrampolineAt, cs.fusedTail, cs.whileByHead
		do
			local lPc = wspan.latchPc
			local hOp = insOp[atPc]
			local hNext = nextPcOf[atPc]
			local hExitTgt = -1
			if hOp == LOP_JUMPIF or hOp == LOP_JUMPIFNOT then
				hExitTgt = hNext + insD[atPc]
			elseif
				hOp == LOP_JUMPIFEQ
				or hOp == LOP_JUMPIFNOTEQ
				or hOp == LOP_JUMPIFLT
				or hOp == LOP_JUMPIFNOTLT
				or hOp == LOP_JUMPIFLE
				or hOp == LOP_JUMPIFNOTLE
				or hOp == LOP_JUMPXEQKN
			then
				hExitTgt = hNext - 1 + insD[atPc]
			end
			-- Also recognize 2-op and 3-op while headers:
			-- 2-op: (LOADN | GETTABLE) + exit JUMPIF*
			-- 3-op: (GETTABLEN | GETTABLE | GETTABLEKS) + LOADN + exit JUMPIF* (e.g. `while st[1] > 0`, `while t.n > 0`).
			local h2Op = -1
			local h2Pc = -1
			local h2Next = -1
			local h3Op = -1
			local h3Pc = -1
			local h3Next = -1
			if
				hExitTgt ~= wspan.afterLoopPc
				and (hOp == LOP_LOADN or hOp == LOP_GETTABLE or hOp == LOP_GETTABLEN or hOp == LOP_GETTABLEKS)
				and hNext < lPc
				and not jumpTargets[hNext]
			then
				local op2 = insOp[hNext]
				if op2 ~= nil then
					local p2Next = nextPcOf[hNext]
					local tgt2 = -1
					if
						(hOp == LOP_LOADN or hOp == LOP_GETTABLE)
						and (
							op2 == LOP_JUMPIFEQ
							or op2 == LOP_JUMPIFNOTEQ
							or op2 == LOP_JUMPIFLT
							or op2 == LOP_JUMPIFNOTLT
							or op2 == LOP_JUMPIFLE
							or op2 == LOP_JUMPIFNOTLE
						)
					then
						tgt2 = p2Next - 1 + insD[hNext]
					end
					if tgt2 == wspan.afterLoopPc and compiledOps[p2Next] ~= nil then
						h2Op = op2
						h2Pc = hNext
						h2Next = p2Next
					elseif
						(hOp == LOP_GETTABLEN or hOp == LOP_GETTABLE or hOp == LOP_GETTABLEKS)
						and op2 == LOP_LOADN
						and p2Next < lPc
						and not jumpTargets[p2Next]
					then
						local op3 = insOp[p2Next]
						if
							op3 == LOP_JUMPIFLT
							or op3 == LOP_JUMPIFNOTLT
							or op3 == LOP_JUMPIFLE
							or op3 == LOP_JUMPIFNOTLE
						then
							local p3Next = nextPcOf[p2Next]
							if p3Next - 1 + insD[p2Next] == wspan.afterLoopPc and compiledOps[p3Next] ~= nil then
								h2Op = op2
								h2Pc = hNext
								h2Next = p2Next
								h3Op = op3
								h3Pc = p2Next
								h3Next = p3Next
							end
						end
					end
				end
			end
			-- Compute single-step / inner-exit properties for the loop body.
			local scanStart = if hExitTgt == wspan.afterLoopPc and compiledOps[hNext] ~= nil
				then hNext
				elseif h3Pc >= 1 then h3Next
				elseif h2Pc >= 1 then h2Next
				else atPc
			local wSingle = true
			local wInnerExit = false
			for p = scanStart, lPc - 1 do
				if compiledOps[p] ~= nil and not fusedTail[p] and not noTrampolineAt[p] then
					wSingle = false
				end
				local iop = insOp[p]
				if iop ~= nil then
					if iop == LOP_RETURN then
						wInnerExit = true
					elseif
						iop == LOP_FORNPREP
						or iop == LOP_FORGPREP_INEXT
						or iop == LOP_FORGPREP_NEXT
						or iop == LOP_FORGPREP
						or whileByHead[p] ~= nil
					then
						wSingle = false
					elseif
						iop == LOP_JUMP
						or iop == LOP_JUMPBACK
						or iop == LOP_JUMPX
						or iop == LOP_JUMPIF
						or iop == LOP_JUMPIFNOT
						or iop == LOP_JUMPIFEQ
						or iop == LOP_JUMPIFLE
						or iop == LOP_JUMPIFLT
						or iop == LOP_JUMPIFNOTEQ
						or iop == LOP_JUMPIFNOTLE
						or iop == LOP_JUMPIFNOTLT
						or iop == LOP_JUMPXEQKNIL
						or iop == LOP_JUMPXEQKB
						or iop == LOP_JUMPXEQKN
						or iop == LOP_JUMPXEQKS
					then
						local isOneW = iop == LOP_JUMP
							or iop == LOP_JUMPBACK
							or iop == LOP_JUMPX
							or iop == LOP_JUMPIF
							or iop == LOP_JUMPIFNOT
						local tgt = (if isOneW then nextPcOf[p] else nextPcOf[p] - 1) + insD[p]
						if tgt < wspan.bodyStartPc or tgt > lPc then
							wInnerExit = true
						elseif tgt <= p and tgt ~= wspan.bodyStartPc then
							wSingle = false
						end
					elseif iop == LOP_LOADB and insC[p] ~= 0 then
						local tgt = nextPcOf[p] + insC[p]
						if tgt < wspan.bodyStartPc or tgt > lPc then
							wInnerExit = true
						elseif tgt <= p then
							wSingle = false
						end
					end
				end
			end

			local lifted: Handler? = nil
			local afterFn: Handler? = compiledOps[wspan.afterLoopPc]
			local outer = wspan.outerLoop
			local wAfterIsLatch = false
			if outer ~= nil then
				if
					wspan.afterLoopPc == outer.latchPc
					or (outer.kind == 5 and wspan.afterLoopPc == outer.bodyStartPc)
				then
					afterFn = LATCH_RET :: any
					wAfterIsLatch = true
				elseif wspan.afterLoopPc < outer.bodyStartPc or wspan.afterLoopPc > outer.latchPc then
					afterFn = makeLoopExit(outer, wspan.afterLoopPc)
				end
			end
			if hExitTgt == wspan.afterLoopPc and compiledOps[hNext] ~= nil and afterFn ~= nil and wSingle then
				local bodyNext = compiledOps[hNext]
				local afterH: Handler = afterFn
				local ha, hc, hk, hInv = insA[atPc], insC[atPc], insK[atPc], insUvMut[atPc]
				local function finishWhileExit(stack: Registers): Handler?
					local exitFn = stack[6]
					if exitFn ~= nil then
						stack[6] = nil
						return exitFn
					end
					return nil
				end
				if not wInnerExit then
					if hOp == LOP_JUMPIFNOTLE then
						lifted = function(stack: Registers): Handler?
							while stack[ha] <= stack[hc] do
								bodyNext(stack)
							end
							return afterH
						end
					elseif hOp == LOP_JUMPIFNOTLT then
						lifted = function(stack: Registers): Handler?
							while stack[ha] < stack[hc] do
								bodyNext(stack)
							end
							return afterH
						end
					elseif hOp == LOP_JUMPIFNOT then
						lifted = function(stack: Registers): Handler?
							while stack[ha] do
								bodyNext(stack)
							end
							return afterH
						end
					elseif hOp == LOP_JUMPIFEQ then
						lifted = function(stack: Registers): Handler?
							while stack[ha] ~= stack[hc] do
								bodyNext(stack)
							end
							return afterH
						end
					elseif hOp == LOP_JUMPXEQKN and not hInv then
						lifted = function(stack: Registers): Handler?
							while stack[ha] ~= hk do
								bodyNext(stack)
							end
							return afterH
						end
					end
				elseif hOp == LOP_JUMPIFNOTLE then
					lifted = function(stack: Registers): Handler?
						while stack[ha] <= stack[hc] do
							if bodyNext(stack) == nil then
								return finishWhileExit(stack)
							end
						end
						return afterH
					end
				elseif hOp == LOP_JUMPIFNOTLT then
					lifted = function(stack: Registers): Handler?
						while stack[ha] < stack[hc] do
							if bodyNext(stack) == nil then
								return finishWhileExit(stack)
							end
						end
						return afterH
					end
				end
			elseif h2Pc >= 1 and h3Pc < 1 and afterFn ~= nil and wSingle and not wInnerExit then
				local bodyNext = compiledOps[h2Next]
				local afterH: Handler = afterFn
				local a1, b1, c1, d1 = insA[atPc], insB[atPc], insC[atPc], insD[atPc]
				local a2, c2 = insA[h2Pc], insC[h2Pc]
				if hOp == LOP_LOADN then
					if h2Op == LOP_JUMPIFNOTLT then
						if a2 == a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									stack[a1] = d1
									if not (d1 < stack[c2]) then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						elseif c2 == a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									stack[a1] = d1
									if not (stack[a2] < d1) then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						end
					elseif h2Op == LOP_JUMPIFNOTLE then
						if a2 == a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									stack[a1] = d1
									if not (d1 <= stack[c2]) then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						elseif c2 == a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									stack[a1] = d1
									if not (stack[a2] <= d1) then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						end
					end
				elseif hOp == LOP_GETTABLE then
					if h2Op == LOP_JUMPIFEQ then
						if a2 == a1 and c2 ~= a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									local v = stack[b1][stack[c1]]
									stack[a1] = v
									if v == stack[c2] then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						elseif c2 == a1 and a2 ~= a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									local v = stack[b1][stack[c1]]
									stack[a1] = v
									if stack[a2] == v then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						end
					elseif h2Op == LOP_JUMPIFNOTEQ then
						if a2 == a1 and c2 ~= a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									local v = stack[b1][stack[c1]]
									stack[a1] = v
									if v ~= stack[c2] then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						elseif c2 == a1 and a2 ~= a1 then
							lifted = function(stack: Registers): Handler?
								while true do
									local v = stack[b1][stack[c1]]
									stack[a1] = v
									if stack[a2] ~= v then
										break
									end
									bodyNext(stack)
								end
								return afterH
							end
						end
					end
				end
			elseif h3Pc >= 1 and afterFn ~= nil and wSingle and not wInnerExit then
				local bodyNext = compiledOps[h3Next]
				local afterH: Handler = afterFn
				local a1, b1, c1 = insA[atPc], insB[atPc], insC[atPc]
				local a2, d2 = insA[h2Pc], insD[h2Pc]
				local a3, c3 = insA[h3Pc], insC[h3Pc]
				if hOp == LOP_GETTABLEN and a1 ~= a2 and ((a3 == a2 and c3 == a1) or (a3 == a1 and c3 == a2)) then
					local lhsIsConst = a3 == a2
					if h3Op == LOP_JUMPIFNOTLT and lhsIsConst then
						lifted = function(stack: Registers): Handler?
							while true do
								local v = stack[b1][c1]
								stack[a1], stack[a2] = v, d2
								if not (d2 < v) then
									break
								end
								bodyNext(stack)
							end
							return afterH
						end
					elseif h3Op == LOP_JUMPIFNOTLT then
						lifted = function(stack: Registers): Handler?
							while true do
								local v = stack[b1][c1]
								stack[a1], stack[a2] = v, d2
								if not (v < d2) then
									break
								end
								bodyNext(stack)
							end
							return afterH
						end
					elseif h3Op == LOP_JUMPIFNOTLE and lhsIsConst then
						lifted = function(stack: Registers): Handler?
							while true do
								local v = stack[b1][c1]
								stack[a1], stack[a2] = v, d2
								if not (d2 <= v) then
									break
								end
								bodyNext(stack)
							end
							return afterH
						end
					elseif h3Op == LOP_JUMPIFNOTLE then
						lifted = function(stack: Registers): Handler?
							while true do
								local v = stack[b1][c1]
								stack[a1], stack[a2] = v, d2
								if not (v <= d2) then
									break
								end
								bodyNext(stack)
							end
							return afterH
						end
					end
				end
			end

			if lifted ~= nil then
				compiledOps[atPc] = regMeta(lifted, atPc)
				if wAfterIsLatch then
					noTrampolineAt[atPc] = true
				end
			elseif wSingle then
				local bodyEntry = compiledOps[atPc]
				compiledOps[atPc] = regMeta(function(stack: Registers): Handler?
					while true do
						if bodyEntry(stack) == nil then
							local exitFn = stack[6]
							if exitFn ~= nil then
								stack[6] = nil
								return exitFn
							end
							return nil
						end
					end
				end, atPc)
				noTrampolineAt[atPc] = false
			else
				local bodyEntry = compiledOps[atPc]
				compiledOps[atPc] = regMeta(function(stack: Registers): Handler?
					while true do
						local fn: Handler? = bodyEntry(stack)
						if fn then
							repeat
								fn = (fn :: Handler)(stack)
							until not fn
						end
						if fn == nil then
							local exitFn = stack[6]
							if exitFn ~= nil then
								stack[6] = nil
								return exitFn
							end
							return nil
						end
					end
				end, atPc)
				noTrampolineAt[atPc] = false
			end
			chainDepth[atPc] = 0
		end
	end

	DirectProtoHelpers.buildMakeClosure = function(
		ctx: ModuleContext,
		proto: Proto,
		pdata: PredecodedProto?,
		protoMut: { boolean }?,
		env: { [any]: any },
		compiledEpoch: number,
		entryHandler: Handler,
		totalSlots: number,
		numparams: number,
		isvararg: boolean,
		fixedRetKind: number,
		hasOpenUvCap: boolean,
		needsZero: boolean,
		singleDirectUpval: boolean,
		multiUnboxedCount: number,
		entrySingleShot: boolean,
		needsEntryRootCheck: boolean,
		entryRootChecks: { { key: string, val: any } }?
	): (...any) -> (...any) -> ...any
		-- Per-proto single spare register file + bounded LIFO free list for recursion.
		local spare: Registers? = nil
		local freeHead: Registers? = nil
		local freeCount = 0
		local allocCount = 0
		local poolDirty = false
		local liveEpoch = globalPolicyEpoch

		local function acquirePooled(): Registers?
			local st = spare
			if st ~= nil then
				spare = nil
				return st
			end
			local fh = freeHead
			if fh ~= nil then
				freeHead = fh[5]
				fh[5] = nil
				freeCount -= 1
				return fh
			end
			allocCount += 1
			if
				allocCount >= 512
				and allocCount % 512 == 0
				and hostDebugInfo ~= nil
				and hostDebugInfo(4000, "f") ~= nil
			then
				RuntimeEnv.bumpPolicyEpoch(ctx)
				return nil
			end
			if not poolDirty then
				poolDirty = true
				dirtyPoolCount += 1
				dirtyPoolClears[dirtyPoolCount] = function()
					spare = nil
					freeHead = nil
					freeCount = 0
					poolDirty = false
				end
			end
			return table.create(totalSlots)
		end

		local function releaseStack(s: Registers)
			if hasOpenUvCap and s[4] ~= nil then
				closeAllUpvals(s)
			end
			if spare == nil then
				if needsZero then
					table.clear(s)
				elseif multiUnboxedCount > 0 then
					s[1], s[2], s[3] = nil, nil, nil
				else
					s[1] = nil
				end
				spare = s
			elseif freeCount < FREE_POOL_CAP then
				if needsZero then
					table.clear(s)
				elseif multiUnboxedCount > 0 then
					s[1], s[2], s[3] = nil, nil, nil
				else
					s[1] = nil
				end
				s[5] = freeHead
				freeHead = s
				freeCount += 1
			end
		end

		local function deoptOrBoundary(selfFn: (...any) -> ...any, upvals: any, ...: any): ...any
			if extractMode then
				extractedMeta = (
					{
						ctx = ctx,
						proto = proto,
						pdata = pdata,
						upvals = if singleDirectUpval then { upvals } else upvals,
						upvalMutable = protoMut,
						env = env,
						closure = nil :: any,
					} :: any
				) :: ClosureMeta
				return nil
			end
			if ctx.policyEpoch == compiledEpoch then
				if directEntryDepth > 0 then
					liveEpoch = directLiveEpoch
					return selfFn(...)
				end
				local argc = select("#", ...)
				if argc > 0 and hasHostTaintedEntryArgs(...) then
					ctx.needsHostWrappers = true
					RuntimeEnv.bumpPolicyEpoch(ctx)
					cleanVmEnvs[env] = nil
					RuntimeEnv.markEnvNeedsHostWrappers(env)
				else
					local invalidated = false
					if needsEntryRootCheck then
						if entryRootChecks ~= nil then
							for _, rc in entryRootChecks do
								if rawget(env, rc.key) ~= rc.val then
									RuntimeEnv.invalidateEnvRoot(ctx, env, rc.key)
									invalidated = true
								end
							end
						end
						if not invalidated and argc > 0 then
							for ai = 1, argc do
								local av = select(ai, ...)
								local at = type(av)
								if at == "table" or at == "function" or at == "userdata" then
									(ctx :: any).directEnvEscaped = true
									RuntimeEnv.bumpPolicyEpoch(ctx)
									invalidated = true
									break
								end
							end
						end
					end
					if not invalidated and ctx.policyEpoch == compiledEpoch then
						liveEpoch = globalPolicyEpoch
						return runDirectHostBoundary(selfFn, ...)
					end
				end
			end
			local existing: ClosureMeta? = closureMeta[selfFn]
			local meta: ClosureMeta
			if existing ~= nil then
				meta = existing
			else
				meta = (
					{
						ctx = ctx,
						proto = proto,
						pdata = pdata,
						upvals = if singleDirectUpval then { upvals } else upvals,
						upvalMutable = protoMut,
						env = env,
						closure = selfFn,
					} :: any
				) :: ClosureMeta
				closureMeta[selfFn] = meta
			end
			return DirectProtoHelpers.fallbackDeopt(meta, ...)
		end

		local makeClosure: (...any) -> (...any) -> ...any
		local cleanNoCap = not hasOpenUvCap and not needsZero

		-- Arity-specialized closure factories using literal register slots s[7..10] (SETTABLEN).
		local hasUpvals = proto.nups > 0
		if multiUnboxedCount > 0 then
			-- Zero-table-allocation multi-upvalue (2 or 3 immutable LCT_VAL) closures: upvalues live in s[1..3]!
			if fixedRetKind == 1 and numparams <= 2 then
				if multiUnboxedCount == 2 and entrySingleShot and cleanNoCap then
					if numparams == 0 then
						makeClosure = function(u1: any, u2: any): (...any) -> ...any
							local function __ouroDirectClosure(): any
								if directLiveEpoch ~= liveEpoch then
									return deoptOrBoundary(__ouroDirectClosure, { u1, u2 })
								end
								local st = spare
								if st ~= nil then
									spare = nil
								else
									st = acquirePooled()
									if st == nil then
										return deoptOrBoundary(__ouroDirectClosure, { u1, u2 })
									end
								end
								local s = st :: Registers
								s[1], s[2] = u1, u2
								entryHandler(s)
								local ret = s[1]
								s[1], s[2] = nil, nil
								if spare == nil then
									spare = s
								else
									releaseStack(s)
								end
								return ret
							end
							return __ouroDirectClosure
						end
					elseif numparams == 1 then
						makeClosure = function(u1: any, u2: any): (...any) -> ...any
							local function __ouroDirectClosure(p0: any): any
								if directLiveEpoch ~= liveEpoch then
									return deoptOrBoundary(__ouroDirectClosure, { u1, u2 }, p0)
								end
								local st = spare
								if st ~= nil then
									spare = nil
								else
									st = acquirePooled()
									if st == nil then
										return deoptOrBoundary(__ouroDirectClosure, { u1, u2 }, p0)
									end
								end
								local s = st :: Registers
								s[1], s[2], s[7] = u1, u2, p0
								entryHandler(s)
								local ret = s[1]
								s[1], s[2] = nil, nil
								if spare == nil then
									spare = s
								else
									releaseStack(s)
								end
								return ret
							end
							return __ouroDirectClosure
						end
					else
						makeClosure = function(u1: any, u2: any): (...any) -> ...any
							local function __ouroDirectClosure(p0: any, p1: any): any
								if directLiveEpoch ~= liveEpoch then
									return deoptOrBoundary(__ouroDirectClosure, { u1, u2 }, p0, p1)
								end
								local st = spare
								if st ~= nil then
									spare = nil
								else
									st = acquirePooled()
									if st == nil then
										return deoptOrBoundary(__ouroDirectClosure, { u1, u2 }, p0, p1)
									end
								end
								local s = st :: Registers
								s[1], s[2], s[7], s[8] = u1, u2, p0, p1
								entryHandler(s)
								local ret = s[1]
								s[1], s[2] = nil, nil
								if spare == nil then
									spare = s
								else
									releaseStack(s)
								end
								return ret
							end
							return __ouroDirectClosure
						end
					end
				elseif numparams == 0 then
					makeClosure = function(u1: any, u2: any, u3: any): (...any) -> ...any
						local function __ouroDirectClosure(): any
							if directLiveEpoch ~= liveEpoch then
								return deoptOrBoundary(
									__ouroDirectClosure,
									if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 }
								)
							end
							local st = spare
							if st ~= nil then
								spare = nil
							else
								st = acquirePooled()
								if st == nil then
									return deoptOrBoundary(
										__ouroDirectClosure,
										if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 }
									)
								end
							end
							local s = st :: Registers
							s[1], s[2], s[3] = u1, u2, u3
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
							local ret = s[1]
							if cleanNoCap and spare == nil then
								s[1], s[2], s[3] = nil, nil, nil
								spare = s
							else
								releaseStack(s)
							end
							return ret
						end
						return __ouroDirectClosure
					end
				elseif numparams == 1 then
					makeClosure = function(u1: any, u2: any, u3: any): (...any) -> ...any
						local function __ouroDirectClosure(p0: any): any
							if directLiveEpoch ~= liveEpoch then
								return deoptOrBoundary(
									__ouroDirectClosure,
									if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
									p0
								)
							end
							local st = spare
							if st ~= nil then
								spare = nil
							else
								st = acquirePooled()
								if st == nil then
									return deoptOrBoundary(
										__ouroDirectClosure,
										if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
										p0
									)
								end
							end
							local s = st :: Registers
							s[1], s[2], s[3], s[7] = u1, u2, u3, p0
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
							local ret = s[1]
							if cleanNoCap and spare == nil then
								s[1], s[2], s[3] = nil, nil, nil
								spare = s
							else
								releaseStack(s)
							end
							return ret
						end
						return __ouroDirectClosure
					end
				else
					makeClosure = function(u1: any, u2: any, u3: any): (...any) -> ...any
						local function __ouroDirectClosure(p0: any, p1: any): any
							if directLiveEpoch ~= liveEpoch then
								return deoptOrBoundary(
									__ouroDirectClosure,
									if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
									p0,
									p1
								)
							end
							local st = spare
							if st ~= nil then
								spare = nil
							else
								st = acquirePooled()
								if st == nil then
									return deoptOrBoundary(
										__ouroDirectClosure,
										if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
										p0,
										p1
									)
								end
							end
							local s = st :: Registers
							s[1], s[2], s[3], s[7], s[8] = u1, u2, u3, p0, p1
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
							local ret = s[1]
							if cleanNoCap and spare == nil then
								s[1], s[2], s[3] = nil, nil, nil
								spare = s
							else
								releaseStack(s)
							end
							return ret
						end
						return __ouroDirectClosure
					end
				end
			elseif fixedRetKind == -1 and numparams == 1 and cleanNoCap then
				makeClosure = function(u1: any, u2: any, u3: any): (...any) -> ...any
					local function __ouroDirectClosure(p0: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(
								__ouroDirectClosure,
								if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
								p0
							)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(
									__ouroDirectClosure,
									if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
									p0
								)
							end
						end
						local s = st :: Registers
						s[1], s[2], s[3], s[7] = u1, u2, u3, p0
						if entrySingleShot then
							entryHandler(s)
						else
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
						end
						local nrets = s[3]
						if nrets == 1 then
							local ret = s[1]
							s[1], s[2], s[3] = nil, nil, nil
							if spare == nil then
								spare = s
							else
								releaseStack(s)
							end
							return ret
						elseif nrets == 2 then
							local r1, r2 = s[1], s[2]
							s[1], s[2], s[3] = nil, nil, nil
							if spare == nil then
								spare = s
							else
								releaseStack(s)
							end
							return r1, r2
						elseif nrets == 0 then
							s[1], s[2], s[3] = nil, nil, nil
							if spare == nil then
								spare = s
							else
								releaseStack(s)
							end
							return
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			else
				makeClosure = function(u1: any, u2: any, u3: any): (...any) -> ...any
					local function __ouroDirectClosure(...: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(
								__ouroDirectClosure,
								if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
								...
							)
						end
						local st = acquirePooled()
						if st == nil then
							return deoptOrBoundary(
								__ouroDirectClosure,
								if multiUnboxedCount == 2 then { u1, u2 } else { u1, u2, u3 },
								...
							)
						end
						local s = st :: Registers
						s[1], s[2], s[3] = u1, u2, u3
						for pi = 1, numparams do
							s[REGISTER_BASE + pi] = select(pi, ...)
						end
						local fn: Handler? = entryHandler(s)
						while fn do
							fn = (fn :: Handler)(s)
						end
						if fixedRetKind == 0 then
							releaseStack(s)
							return
						elseif fixedRetKind == 1 then
							local ret = s[1]
							releaseStack(s)
							return ret
						elseif fixedRetKind == 2 then
							local ret1, ret2 = s[1], s[2]
							releaseStack(s)
							return ret1, ret2
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			end
		elseif not isvararg and fixedRetKind == 1 then
			if entrySingleShot and cleanNoCap and numparams <= 4 then
				if numparams == 0 then
					makeClosure = function(upvals: { any }): (...any) -> ...any
						local function __ouroDirectClosure(): any
							if directLiveEpoch ~= liveEpoch then
								return deoptOrBoundary(__ouroDirectClosure, upvals)
							end
							local st = spare
							if st ~= nil then
								spare = nil
							elseif freeHead ~= nil then
								local fh = freeHead :: Registers
								freeHead = fh[5] :: any
								fh[5] = nil
								freeCount -= 1
								st = fh
							else
								st = acquirePooled()
								if st == nil then
									return deoptOrBoundary(__ouroDirectClosure, upvals)
								end
							end
							local s = st :: Registers
							if hasUpvals then
								s[1] = upvals
							end
							entryHandler(s)
							local ret = s[1]
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return ret
						end
						return __ouroDirectClosure
					end
				elseif numparams == 1 then
					if not hasUpvals then
						makeClosure = function(upvals: { any }): (...any) -> ...any
							local function __ouroDirectClosure(p0: any): any
								if directLiveEpoch ~= liveEpoch then
									return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
								end
								local st = spare
								if st ~= nil then
									spare = nil
								elseif freeHead ~= nil then
									local fh = freeHead :: Registers
									freeHead = fh[5] :: any
									fh[5] = nil
									freeCount -= 1
									st = fh
								else
									st = acquirePooled()
									if st == nil then
										return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
									end
								end
								local s = st :: Registers
								s[7] = p0
								entryHandler(s)
								local ret = s[1]
								s[1] = nil
								if spare == nil then
									spare = s
								elseif freeCount < FREE_POOL_CAP then
									s[5] = freeHead
									freeHead = s
									freeCount += 1
								end
								return ret
							end
							return __ouroDirectClosure
						end
					else
						makeClosure = function(upvals: { any }): (...any) -> ...any
							local function __ouroDirectClosure(p0: any): any
								if directLiveEpoch ~= liveEpoch then
									return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
								end
								local st = spare
								if st ~= nil then
									spare = nil
								elseif freeHead ~= nil then
									local fh = freeHead :: Registers
									freeHead = fh[5] :: any
									fh[5] = nil
									freeCount -= 1
									st = fh
								else
									st = acquirePooled()
									if st == nil then
										return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
									end
								end
								local s = st :: Registers
								s[1], s[7] = upvals, p0
								entryHandler(s)
								local ret = s[1]
								s[1] = nil
								if spare == nil then
									spare = s
								elseif freeCount < FREE_POOL_CAP then
									s[5] = freeHead
									freeHead = s
									freeCount += 1
								end
								return ret
							end
							return __ouroDirectClosure
						end
					end
				elseif numparams == 2 then
					if not hasUpvals then
						makeClosure = function(upvals: { any }): (...any) -> ...any
							local function __ouroDirectClosure(p0: any, p1: any): any
								if directLiveEpoch ~= liveEpoch then
									return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
								end
								local st = spare
								if st ~= nil then
									spare = nil
								elseif freeHead ~= nil then
									local fh = freeHead :: Registers
									freeHead = fh[5] :: any
									fh[5] = nil
									freeCount -= 1
									st = fh
								else
									st = acquirePooled()
									if st == nil then
										return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
									end
								end
								local s = st :: Registers
								s[7], s[8] = p0, p1
								entryHandler(s)
								local ret = s[1]
								s[1] = nil
								if spare == nil then
									spare = s
								elseif freeCount < FREE_POOL_CAP then
									s[5] = freeHead
									freeHead = s
									freeCount += 1
								end
								return ret
							end
							return __ouroDirectClosure
						end
					else
						makeClosure = function(upvals: { any }): (...any) -> ...any
							local function __ouroDirectClosure(p0: any, p1: any): any
								if directLiveEpoch ~= liveEpoch then
									return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
								end
								local st = spare
								if st ~= nil then
									spare = nil
								elseif freeHead ~= nil then
									local fh = freeHead :: Registers
									freeHead = fh[5] :: any
									fh[5] = nil
									freeCount -= 1
									st = fh
								else
									st = acquirePooled()
									if st == nil then
										return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
									end
								end
								local s = st :: Registers
								s[1], s[7], s[8] = upvals, p0, p1
								entryHandler(s)
								local ret = s[1]
								s[1] = nil
								if spare == nil then
									spare = s
								elseif freeCount < FREE_POOL_CAP then
									s[5] = freeHead
									freeHead = s
									freeCount += 1
								end
								return ret
							end
							return __ouroDirectClosure
						end
					end
				elseif numparams == 3 then
					makeClosure = function(upvals: { any }): (...any) -> ...any
						local function __ouroDirectClosure(p0: any, p1: any, p2: any): any
							if directLiveEpoch ~= liveEpoch then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
							end
							local st = spare
							if st ~= nil then
								spare = nil
							elseif freeHead ~= nil then
								local fh = freeHead :: Registers
								freeHead = fh[5] :: any
								fh[5] = nil
								freeCount -= 1
								st = fh
							else
								st = acquirePooled()
								if st == nil then
									return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
								end
							end
							local s = st :: Registers
							if hasUpvals then
								s[1], s[7], s[8], s[9] = upvals, p0, p1, p2
							else
								s[7], s[8], s[9] = p0, p1, p2
							end
							entryHandler(s)
							local ret = s[1]
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return ret
						end
						return __ouroDirectClosure
					end
				else
					makeClosure = function(upvals: { any }): (...any) -> ...any
						local function __ouroDirectClosure(p0: any, p1: any, p2: any, p3: any): any
							if directLiveEpoch ~= liveEpoch then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2, p3)
							end
							local st = spare
							if st ~= nil then
								spare = nil
							elseif freeHead ~= nil then
								local fh = freeHead :: Registers
								freeHead = fh[5] :: any
								fh[5] = nil
								freeCount -= 1
								st = fh
							else
								st = acquirePooled()
								if st == nil then
									return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2, p3)
								end
							end
							local s = st :: Registers
							if hasUpvals then
								s[1], s[7], s[8], s[9], s[10] = upvals, p0, p1, p2, p3
							else
								s[7], s[8], s[9], s[10] = p0, p1, p2, p3
							end
							entryHandler(s)
							local ret = s[1]
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return ret
						end
						return __ouroDirectClosure
					end
				end
			elseif numparams == 0 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(): any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals)
							end
						end
						local s = st :: Registers
						s[1] = upvals
						local h: Handler? = entryHandler(s)
						if h then
							repeat
								h = (h :: Handler)(s)
							until not h
						end
						local ret = s[1]
						if cleanNoCap and spare == nil then
							s[1] = nil
							spare = s
						else
							releaseStack(s)
						end
						return ret
					end
					return __ouroDirectClosure
				end
			elseif numparams == 1 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any): any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
							end
						end
						local s = st :: Registers
						s[1], s[7] = upvals, p0
						local h: Handler? = entryHandler(s)
						if h then
							repeat
								h = (h :: Handler)(s)
							until not h
						end
						local ret = s[1]
						if cleanNoCap and spare == nil then
							s[1] = nil
							spare = s
						else
							releaseStack(s)
						end
						return ret
					end
					return __ouroDirectClosure
				end
			elseif numparams == 2 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any): any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
							end
						end
						local s = st :: Registers
						s[1], s[7], s[8] = upvals, p0, p1
						local h: Handler? = entryHandler(s)
						if h then
							repeat
								h = (h :: Handler)(s)
							until not h
						end
						local ret = s[1]
						if cleanNoCap and spare == nil then
							s[1] = nil
							spare = s
						else
							releaseStack(s)
						end
						return ret
					end
					return __ouroDirectClosure
				end
			elseif numparams == 3 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any, p2: any): any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
							end
						end
						local s = st :: Registers
						s[1], s[7], s[8], s[9] = upvals, p0, p1, p2
						local h: Handler? = entryHandler(s)
						if h then
							repeat
								h = (h :: Handler)(s)
							until not h
						end
						local ret = s[1]
						if cleanNoCap and spare == nil then
							s[1] = nil
							spare = s
						else
							releaseStack(s)
						end
						return ret
					end
					return __ouroDirectClosure
				end
			else
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(...: any): any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
						end
						local st = acquirePooled()
						if st == nil then
							return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
						end
						local s = st :: Registers
						s[1] = upvals
						for pi = 1, numparams do
							s[REGISTER_BASE + pi] = select(pi, ...)
						end
						local fn: Handler? = entryHandler(s)
						while fn do
							fn = (fn :: Handler)(s)
						end
						local ret = s[1]
						releaseStack(s)
						return ret
					end
					return __ouroDirectClosure
				end
			end
		elseif not isvararg and fixedRetKind == 0 then
			if numparams == 0 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure()
						if directLiveEpoch ~= liveEpoch then
							deoptOrBoundary(__ouroDirectClosure, upvals)
							return
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								deoptOrBoundary(__ouroDirectClosure, upvals)
								return
							end
						end
						local s = st :: Registers
						if hasUpvals then
							s[1] = upvals
						end
						if entrySingleShot then
							entryHandler(s)
						else
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
						end
						if cleanNoCap and spare == nil then
							s[1] = nil
							spare = s
						else
							releaseStack(s)
						end
					end
					return __ouroDirectClosure
				end
			elseif numparams == 1 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any)
						if directLiveEpoch ~= liveEpoch then
							deoptOrBoundary(__ouroDirectClosure, upvals, p0)
							return
						end
						local st = spare
						if st ~= nil then
							spare = nil
						elseif freeHead ~= nil then
							local fh = freeHead :: Registers
							freeHead = fh[5] :: any
							fh[5] = nil
							freeCount -= 1
							st = fh
						else
							st = acquirePooled()
							if st == nil then
								deoptOrBoundary(__ouroDirectClosure, upvals, p0)
								return
							end
						end
						local s = st :: Registers
						if hasUpvals then
							s[1], s[7] = upvals, p0
						else
							s[7] = p0
						end
						if entrySingleShot then
							entryHandler(s)
						else
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
						end
						if cleanNoCap then
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
						else
							releaseStack(s)
						end
					end
					return __ouroDirectClosure
				end
			elseif numparams == 2 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any)
						if directLiveEpoch ~= liveEpoch then
							deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
							return
						end
						local st = spare
						if st ~= nil then
							spare = nil
						elseif freeHead ~= nil then
							local fh = freeHead :: Registers
							freeHead = fh[5] :: any
							fh[5] = nil
							freeCount -= 1
							st = fh
						else
							st = acquirePooled()
							if st == nil then
								deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
								return
							end
						end
						local s = st :: Registers
						if hasUpvals then
							s[1], s[7], s[8] = upvals, p0, p1
						else
							s[7], s[8] = p0, p1
						end
						if entrySingleShot then
							entryHandler(s)
						else
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
						end
						if cleanNoCap then
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
						else
							releaseStack(s)
						end
					end
					return __ouroDirectClosure
				end
			elseif numparams == 3 then
				if entrySingleShot and cleanNoCap then
					makeClosure = function(upvals: { any }): (...any) -> ...any
						local function __ouroDirectClosure(p0: any, p1: any, p2: any)
							if directLiveEpoch ~= liveEpoch then
								deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
								return
							end
							local st = spare
							if st ~= nil then
								spare = nil
							elseif freeHead ~= nil then
								local fh = freeHead :: Registers
								freeHead = fh[5] :: any
								fh[5] = nil
								freeCount -= 1
								st = fh
							else
								st = acquirePooled()
								if st == nil then
									deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
									return
								end
							end
							local s = st :: Registers
							if hasUpvals then
								s[1], s[7], s[8], s[9] = upvals, p0, p1, p2
							else
								s[7], s[8], s[9] = p0, p1, p2
							end
							entryHandler(s)
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
						end
						return __ouroDirectClosure
					end
				else
					makeClosure = function(upvals: { any }): (...any) -> ...any
						local function __ouroDirectClosure(p0: any, p1: any, p2: any)
							if directLiveEpoch ~= liveEpoch then
								deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
								return
							end
							local st = spare
							if st ~= nil then
								spare = nil
							else
								st = acquirePooled()
								if st == nil then
									deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
									return
								end
							end
							local s = st :: Registers
							if hasUpvals then
								s[1], s[7], s[8], s[9] = upvals, p0, p1, p2
							else
								s[7], s[8], s[9] = p0, p1, p2
							end
							if entrySingleShot then
								entryHandler(s)
							else
								local h: Handler? = entryHandler(s)
								while h do
									h = (h :: Handler)(s)
								end
							end
							if cleanNoCap and spare == nil then
								s[1] = nil
								spare = s
							else
								releaseStack(s)
							end
						end
						return __ouroDirectClosure
					end
				end
			else
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(...: any)
						if directLiveEpoch ~= liveEpoch then
							deoptOrBoundary(__ouroDirectClosure, upvals, ...)
							return
						end
						local st = acquirePooled()
						if st == nil then
							deoptOrBoundary(__ouroDirectClosure, upvals, ...)
							return
						end
						local s = st :: Registers
						s[1] = upvals
						for pi = 1, numparams do
							s[REGISTER_BASE + pi] = select(pi, ...)
						end
						local fn: Handler? = entryHandler(s)
						while fn do
							fn = (fn :: Handler)(s)
						end
						releaseStack(s)
					end
					return __ouroDirectClosure
				end
			end
		elseif not isvararg and fixedRetKind == 2 then
			if numparams == 1 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any): (any, any)
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
							end
						end
						local s = st :: Registers
						s[1], s[7] = upvals, p0
						local fn: Handler? = entryHandler(s)
						while fn do
							fn = (fn :: Handler)(s)
						end
						local ret1, ret2 = s[1], s[2]
						if cleanNoCap and spare == nil then
							s[1], s[2] = nil, nil
							spare = s
						else
							releaseStack(s)
						end
						return ret1, ret2
					end
					return __ouroDirectClosure
				end
			elseif numparams == 2 then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any): (any, any)
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
							end
						end
						local s = st :: Registers
						s[1], s[7], s[8] = upvals, p0, p1
						local fn: Handler? = entryHandler(s)
						while fn do
							fn = (fn :: Handler)(s)
						end
						local ret1, ret2 = s[1], s[2]
						if cleanNoCap and spare == nil then
							s[1], s[2] = nil, nil
							spare = s
						else
							releaseStack(s)
						end
						return ret1, ret2
					end
					return __ouroDirectClosure
				end
			else
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(...: any): (any, any)
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
						end
						local st = acquirePooled()
						if st == nil then
							return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
						end
						local s = st :: Registers
						s[1] = upvals
						for pi = 1, numparams do
							s[REGISTER_BASE + pi] = select(pi, ...)
						end
						local fn: Handler? = entryHandler(s)
						while fn do
							fn = (fn :: Handler)(s)
						end
						local ret1, ret2 = s[1], s[2]
						releaseStack(s)
						return ret1, ret2
					end
					return __ouroDirectClosure
				end
			end
		elseif isvararg and numparams == 0 and fixedRetKind == 1 and entrySingleShot and cleanNoCap then
			makeClosure = function(upvals: { any }): (...any) -> ...any
				local function __ouroDirectClosure(...: any): ...any
					if directLiveEpoch ~= liveEpoch then
						return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
					end
					local st = spare
					if st ~= nil then
						spare = nil
					elseif freeHead ~= nil then
						local fh = freeHead :: Registers
						freeHead = fh[5] :: any
						fh[5] = nil
						freeCount -= 1
						st = fh
					else
						st = acquirePooled()
						if st == nil then
							return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
						end
					end
					local s = st :: Registers
					if hasUpvals then
						s[1] = upvals
					end
					local nv = select("#", ...)
					if nv == 0 then
						s[2], s[3] = EMPTY_VARARGS, 0
						entryHandler(s)
						local ret = s[1]
						s[1], s[2] = nil, nil
						if spare == nil then
							spare = s
						elseif freeCount < FREE_POOL_CAP then
							s[5] = freeHead
							freeHead = s
							freeCount += 1
						end
						return ret
					end
					local co: thread? = nil
					local prevSlots = 0
					if
						resumingDirectCoroutineDepth == 0
						and directBoundaryThread ~= nil
						and (cachedVarargCo == nil or cachedVarargCo == directBoundaryThread)
					then
						cachedVarargCo = directBoundaryThread
						prevSlots = cachedVarargSlots
						if prevSlots + nv > MAX_ACTIVE_STACK_SLOTS then
							hostError("too many results to unpack", 0)
						end
						cachedVarargSlots = prevSlots + nv
					else
						co = coRunning()
						prevSlots = getVarargSlots(co :: thread)
						if prevSlots + nv > MAX_ACTIVE_STACK_SLOTS then
							hostError("too many results to unpack", 0)
						end
						setVarargSlots(co :: thread, prevSlots + nv)
					end
					s[2], s[3] = { ... }, nv
					entryHandler(s)
					if co == nil then
						cachedVarargSlots = prevSlots
					else
						setVarargSlots(co, prevSlots)
					end
					local ret = s[1]
					s[1], s[2] = nil, nil
					if spare == nil then
						spare = s
					elseif freeCount < FREE_POOL_CAP then
						s[5] = freeHead
						freeHead = s
						freeCount += 1
					end
					return ret
				end
				return __ouroDirectClosure
			end
		elseif isvararg then
			makeClosure = function(upvals: { any }): (...any) -> ...any
				local function __ouroDirectClosure(...: any): ...any
					if directLiveEpoch ~= liveEpoch then
						return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
					end
					local st = spare
					if st ~= nil then
						spare = nil
					else
						st = acquirePooled()
						if st == nil then
							return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
						end
					end
					local s = st :: Registers
					s[1] = upvals
					local nArgs = select("#", ...)
					if numparams > 0 then
						for pi = 1, numparams do
							s[REGISTER_BASE + pi] = if pi <= nArgs then select(pi, ...) else nil
						end
					end
					local nv = nArgs - numparams
					local co: thread? = nil
					local prevSlots = 0
					if nv > 0 then
						if
							resumingDirectCoroutineDepth == 0
							and directBoundaryThread ~= nil
							and (cachedVarargCo == nil or cachedVarargCo == directBoundaryThread)
						then
							cachedVarargCo = directBoundaryThread
							prevSlots = cachedVarargSlots
							if prevSlots + nv > MAX_ACTIVE_STACK_SLOTS then
								hostError("too many results to unpack", 0)
							end
							cachedVarargSlots = prevSlots + nv
						else
							co = coRunning()
							prevSlots = getVarargSlots(co :: thread)
							if prevSlots + nv > MAX_ACTIVE_STACK_SLOTS then
								hostError("too many results to unpack", 0)
							end
							setVarargSlots(co :: thread, prevSlots + nv)
						end
						local va: { any }
						if numparams == 0 then
							va = { ... }
						else
							va = table.create(nv)
							for vi = 1, nv do
								va[vi] = select(numparams + vi, ...)
							end
						end
						s[2], s[3] = va, nv
					else
						s[2], s[3] = EMPTY_VARARGS, 0
					end
					local fn: Handler? = entryHandler(s)
					while fn do
						fn = (fn :: Handler)(s)
					end
					if nv > 0 then
						if co == nil then
							cachedVarargSlots = prevSlots
						else
							setVarargSlots(co, prevSlots)
						end
					end
					if fixedRetKind == 0 then
						releaseStack(s)
						return
					elseif fixedRetKind == 1 then
						local ret = s[1]
						if cleanNoCap and spare == nil then
							s[1], s[2] = nil, nil
							spare = s
						else
							releaseStack(s)
						end
						return ret
					elseif fixedRetKind == 2 then
						local ret1, ret2 = s[1], s[2]
						releaseStack(s)
						return ret1, ret2
					end
					return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
				end
				return __ouroDirectClosure
			end
		elseif numparams == 0 then
			makeClosure = function(upvals: { any }): (...any) -> ...any
				local function __ouroDirectClosure(): ...any
					if directLiveEpoch ~= liveEpoch then
						return deoptOrBoundary(__ouroDirectClosure, upvals)
					end
					local st = spare
					if st ~= nil then
						spare = nil
					else
						st = acquirePooled()
						if st == nil then
							return deoptOrBoundary(__ouroDirectClosure, upvals)
						end
					end
					local s = st :: Registers
					s[1] = upvals
					local h: Handler? = entryHandler(s)
					while h do
						h = (h :: Handler)(s)
					end
					local nrets = s[3]
					if nrets == 1 then
						local ret = s[1]
						if cleanNoCap and spare == nil then
							s[1] = nil
							spare = s
						else
							releaseStack(s)
						end
						return ret
					elseif nrets == 2 then
						local r1, r2 = s[1], s[2]
						if cleanNoCap and spare == nil then
							s[1], s[2] = nil, nil
							spare = s
						else
							releaseStack(s)
						end
						return r1, r2
					end
					return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
				end
				return __ouroDirectClosure
			end
		elseif numparams == 1 then
			if entrySingleShot and cleanNoCap then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						elseif freeHead ~= nil then
							local fh = freeHead :: Registers
							freeHead = fh[5] :: any
							fh[5] = nil
							freeCount -= 1
							st = fh
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
							end
						end
						local s = st :: Registers
						s[1], s[7] = upvals, p0
						entryHandler(s)
						local nrets = s[3]
						if nrets == 1 then
							local ret = s[1]
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return ret
						elseif nrets == 2 then
							local r1, r2 = s[1], s[2]
							s[1], s[2] = nil, nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return r1, r2
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			else
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0)
							end
						end
						local s = st :: Registers
						s[1], s[7] = upvals, p0
						local h: Handler? = entryHandler(s)
						while h do
							h = (h :: Handler)(s)
						end
						local nrets = s[3]
						if nrets == 1 then
							local ret = s[1]
							if cleanNoCap and spare == nil then
								s[1] = nil
								spare = s
							else
								releaseStack(s)
							end
							return ret
						elseif nrets == 2 then
							local r1, r2 = s[1], s[2]
							if cleanNoCap and spare == nil then
								s[1], s[2] = nil, nil
								spare = s
							else
								releaseStack(s)
							end
							return r1, r2
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			end
		elseif numparams == 2 then
			if entrySingleShot and cleanNoCap then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						elseif freeHead ~= nil then
							local fh = freeHead :: Registers
							freeHead = fh[5] :: any
							fh[5] = nil
							freeCount -= 1
							st = fh
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
							end
						end
						local s = st :: Registers
						s[1], s[7], s[8] = upvals, p0, p1
						entryHandler(s)
						local nrets = s[3]
						if nrets == 1 then
							local ret = s[1]
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return ret
						elseif nrets == 2 then
							local r1, r2 = s[1], s[2]
							s[1], s[2] = nil, nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return r1, r2
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			else
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1)
							end
						end
						local s = st :: Registers
						s[1], s[7], s[8] = upvals, p0, p1
						local h: Handler? = entryHandler(s)
						while h do
							h = (h :: Handler)(s)
						end
						local nrets = s[3]
						if nrets == 1 then
							local ret = s[1]
							if cleanNoCap and spare == nil then
								s[1] = nil
								spare = s
							else
								releaseStack(s)
							end
							return ret
						elseif nrets == 2 then
							local r1, r2 = s[1], s[2]
							if cleanNoCap and spare == nil then
								s[1], s[2] = nil, nil
								spare = s
							else
								releaseStack(s)
							end
							return r1, r2
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			end
		elseif numparams == 3 then
			if entrySingleShot and cleanNoCap then
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any, p2: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						elseif freeHead ~= nil then
							local fh = freeHead :: Registers
							freeHead = fh[5] :: any
							fh[5] = nil
							freeCount -= 1
							st = fh
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
							end
						end
						local s = st :: Registers
						if hasUpvals then
							s[1], s[7], s[8], s[9] = upvals, p0, p1, p2
						else
							s[7], s[8], s[9] = p0, p1, p2
						end
						entryHandler(s)
						local nrets = s[3]
						if nrets == 1 then
							local ret = s[1]
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return ret
						elseif nrets == 2 then
							local r1, r2 = s[1], s[2]
							s[1], s[2] = nil, nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return r1, r2
						elseif nrets == 0 then
							s[1] = nil
							if spare == nil then
								spare = s
							elseif freeCount < FREE_POOL_CAP then
								s[5] = freeHead
								freeHead = s
								freeCount += 1
							end
							return
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			else
				makeClosure = function(upvals: { any }): (...any) -> ...any
					local function __ouroDirectClosure(p0: any, p1: any, p2: any): ...any
						if directLiveEpoch ~= liveEpoch then
							return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
						end
						local st = spare
						if st ~= nil then
							spare = nil
						else
							st = acquirePooled()
							if st == nil then
								return deoptOrBoundary(__ouroDirectClosure, upvals, p0, p1, p2)
							end
						end
						local s = st :: Registers
						if hasUpvals then
							s[1], s[7], s[8], s[9] = upvals, p0, p1, p2
						else
							s[7], s[8], s[9] = p0, p1, p2
						end
						if entrySingleShot then
							entryHandler(s)
						else
							local h: Handler? = entryHandler(s)
							while h do
								h = (h :: Handler)(s)
							end
						end
						local nrets = s[3]
						if nrets == 1 then
							local ret = s[1]
							if cleanNoCap and spare == nil then
								s[1] = nil
								spare = s
							else
								releaseStack(s)
							end
							return ret
						elseif nrets == 2 then
							local r1, r2 = s[1], s[2]
							if cleanNoCap and spare == nil then
								s[1], s[2] = nil, nil
								spare = s
							else
								releaseStack(s)
							end
							return r1, r2
						end
						return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
					end
					return __ouroDirectClosure
				end
			end
		else
			makeClosure = function(upvals: { any }): (...any) -> ...any
				local function __ouroDirectClosure(...: any): ...any
					if directLiveEpoch ~= liveEpoch then
						return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
					end
					local st = acquirePooled()
					if st == nil then
						return deoptOrBoundary(__ouroDirectClosure, upvals, ...)
					end
					local s = st :: Registers
					s[1] = upvals
					for pi = 1, numparams do
						s[REGISTER_BASE + pi] = select(pi, ...)
					end
					local fn: Handler? = entryHandler(s)
					while fn do
						fn = (fn :: Handler)(s)
					end
					return DirectProtoHelpers.runGeneralReturn(s, releaseStack)
				end
				return __ouroDirectClosure
			end
		end

		return makeClosure
	end
end)()

-- Canonical Direct closure instantiation: every chunk and inner closure shares a single identity,
-- entering runDirectHostBoundary automatically on external host calls (directEntryDepth == 0)
-- and running raw without xpcall overhead on all in-VM guest calls!
-- Top-level chunks (nups == 0, uncompiled) compile lazily on first invocation (matching Threaded.instantiateClosure),
-- while 100% upfront verification has already completed in Loader/Verifier.
local function instantiateClosure(
	ctx: ModuleContext,
	proto: Proto,
	upvals: { any },
	env: { [any]: any }
): (...any) -> ...any
	local byId: { [number]: DirectCompiledProto }? = (ctx :: any).directProtos
	local cached = if byId ~= nil then byId[proto.id + 1] else nil
	if proto.nups == 0 and (cached == nil or cached.epoch ~= ctx.policyEpoch or cached.env ~= env) then
		local compiledInner: ((...any) -> ...any)? = nil
		local compiledEpoch = -1
		local topMeta: ClosureMeta = {
			ctx = ctx,
			proto = proto,
			pdata = ctx.predecoded[proto.id + 1],
			upvals = upvals,
			upvalMutable = nil,
			env = env,
			closure = nil :: any,
		}
		local function lazyDirectChunk(...: any): ...any
			local fn = compiledInner
			if fn == nil or ctx.policyEpoch ~= compiledEpoch then
				local compiled = getDirectProto(ctx, proto, env)
				fn = compiled.makeClosure(EMPTY_UPVALS)
				compiledInner = fn
				compiledEpoch = compiled.epoch
				topMeta.pdata = compiled.pdata
			end
			if directEntryDepth == 0 and ctx.ownsEnv and ctx.policyEpoch == compiledEpoch and select("#", ...) == 0 then
				return runDirectHostBoundary(fn :: (...any) -> ...any)
			end
			return (fn :: (...any) -> ...any)(...)
		end
		topMeta.closure = lazyDirectChunk
		closureMeta[lazyDirectChunk] = topMeta
		return lazyDirectChunk
	end
	local compiled = getDirectProto(ctx, proto, env)
	local mutMap = RuntimeEnv.computeModuleUpvalMutability(ctx)
	local protoMut = mutMap[proto.id + 1]
	local inner: (...any) -> ...any
	if compiled.multiUnboxed == 2 then
		inner = compiled.makeClosure(upvals[1], upvals[2])
	elseif compiled.multiUnboxed == 3 then
		inner = compiled.makeClosure(upvals[1], upvals[2], upvals[3])
	else
		local innerArg: any = if proto.nups == 1 and (protoMut == nil or protoMut[1] == true) then upvals[1] else upvals
		inner = compiled.makeClosure(innerArg)
	end
	local topMeta: ClosureMeta = {
		ctx = ctx,
		proto = proto,
		pdata = compiled.pdata,
		upvals = upvals,
		upvalMutable = protoMut,
		env = env,
		closure = inner,
	}
	closureMeta[inner] = topMeta
	return inner
end

return table.freeze({
	canUseDirect = canUseDirect,
	instantiateClosure = instantiateClosure,
	registerThreaded = registerThreaded,
	registerThreadedLoader = registerThreadedLoader,
	EMPTY_UPVALS = EMPTY_UPVALS,
})
