--!strict
-- Opt-in ResourceLimits stdlib wrapper factory for the Luau VM.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.
local Types = require("../Types")
type ResourceLimits = Types.ResourceLimits

export type PatternBudget = {
	maxPatternLength: number?,
	maxPatternSteps: number?,
	maxStringLength: number?,
	chargeMemory: ((bytes: number) -> ())?,
	checkTimeout: (() -> ())?,
}

export type ResourceLimitsDeps = {
	chargeMemory: (ctx: any, bytes: number) -> (),
	checkActiveTimeout: (ctx: any) -> (),
	getActiveModuleContext: () -> any,
	getActiveThreadState: (co: thread) -> any,
	wrapExtractedValue: (val: any, rlWrappers: { [unknown]: unknown }?) -> any,
	registerVmWrapper: (fn: unknown, name: string) -> (),
	checkTableSizeForInsert: (tbl: { [any]: any }, maxTbl: number, posInt: number?, errLevel: number) -> (),
	rlWrappedToRaw: { [unknown]: unknown },
	roProxyData: { [any]: any },
	vmTable: { [string]: any },
	vmTableInsert: (...any) -> (),
	vmTableMove: (...any) -> { unknown },
	vmStringGsub: (...any) -> (string, number),
	getPatternMatch: () -> any,
	markEnvWriteIfTracked: (tbl: { [any]: any }, val: unknown, force: boolean?) -> (),
}

local hostError: (any, number?) -> never, hostNext: ({ [any]: any }, any?) -> (any, any), hostPcall: (any, ...any) -> (boolean, ...any) =
	error :: any, next :: any, pcall :: any
local hostTableInsert: (...any) -> (), hostTableMove: (...any) -> { unknown } = table.insert :: any, table.move :: any

local hTostring: any, hRep: any, hFormat: any, hChar: any, hUpper: any, hLower: any, hRev: any =
	tostring, string.rep, string.format, string.char, string.upper, string.lower, string.reverse
local hSub: any, hFind: any, hMatch: any, hGmatch: any, hGsub: any =
	string.sub, string.find, string.match, string.gmatch, string.gsub
local hPack: any, hUnpack: any, hSplit: any = (string :: any).pack, (string :: any).unpack, (string :: any).split
local hTCreate: any, hTConcat: any, hTPack: any, hTClone: any = table.create, table.concat, table.pack, table.clone
local hUtf8Char: any, hUtf8Graph: any, hUtf8Nfd: any, hUtf8Nfc: any =
	if utf8 then utf8.char else nil,
	if utf8 then (utf8 :: any).graphemes else nil,
	if utf8 then (utf8 :: any).nfdnormalize else nil,
	if utf8 then (utf8 :: any).nfcnormalize else nil
local hOsDate: any = if os ~= nil then (os :: any).date else nil
local hBufCreate: any, hBufFrom: any, hBufRead: any, hBufTo: any =
	if buffer then buffer.create else nil,
	if buffer then buffer.fromstring else nil,
	if buffer then buffer.readstring else nil,
	if buffer then buffer.tostring else nil

local PACK_FIXED_SIZE: { [string]: number } =
	{ b = 1, B = 1, x = 1, h = 2, H = 2, f = 4, l = 4, L = 4, d = 8, n = 8, j = 8, J = 8, T = 8 }
local createdTableCap: { [any]: number } = setmetatable({}, { __mode = "k" }) :: any

local function readDigits(s: string, pos: number, len: number): (number?, number)
	local startPos = pos
	while pos <= len do
		local b = string.byte(s, pos) :: number
		if b < 48 or b > 57 then
			break
		end
		pos += 1
	end
	return if pos == startPos then nil else tonumber(string.sub(s, startPos, pos - 1)), pos
end

local function scalarStrLen(v: unknown): number?
	local tv = type(v)
	return if tv == "string" then #(v :: string) elseif tv == "number" then #tostring(v) else nil
end

local function countPackSpecSize(fmt: string, args: { [number]: unknown, n: number }, checkLen: (number) -> ()): number
	local i, len, total, argIdx, maxAlign = 1, #fmt, 0, 0, 1
	local function addAligned(sz: number, align: number)
		local eff = math.min(align, maxAlign)
		if eff > 1 and total % eff ~= 0 then
			total += eff - (total % eff)
		end
		total += sz
		checkLen(total)
	end
	while i <= len do
		local ch = string.sub(fmt, i, i)
		i += 1
		local fsz = PACK_FIXED_SIZE[ch]
		if ch == " " or ch == "<" or ch == ">" or ch == "=" then
			continue
		elseif ch == "!" then
			local n, nxt = readDigits(fmt, i, len)
			local al = n or 4
			i, maxAlign = nxt, if al >= 1 and al <= 16 then al else maxAlign
		elseif fsz ~= nil then
			argIdx += if ch ~= "x" then 1 else 0
			addAligned(fsz, fsz)
		elseif ch == "i" or ch == "I" or ch == "c" then
			local n, nxt = readDigits(fmt, i, len)
			argIdx, i = argIdx + 1, nxt
			local sz = if ch == "c" then n else (n or 4)
			if sz ~= nil then
				checkLen(sz)
				addAligned(sz, if ch == "c" then 1 else sz)
			end
		elseif ch == "z" or ch == "s" then
			argIdx += 1
			local prefixSz = 0
			if ch == "s" then
				local n, nxt = readDigits(fmt, i, len)
				i, prefixSz = nxt, n or 8
				checkLen(prefixSz)
			end
			local slen = scalarStrLen(args[argIdx]) or 0
			checkLen(if ch == "z" then slen + 1 else slen)
			addAligned(if ch == "z" then slen + 1 else prefixSz + slen, if ch == "z" then 1 else prefixSz)
		elseif ch == "X" and i <= len then
			local nextCh = string.sub(fmt, i, i)
			i += 1
			local nfsz = PACK_FIXED_SIZE[nextCh]
			if nfsz ~= nil and nfsz > 1 then
				addAligned(0, nfsz)
			elseif nextCh == "i" or nextCh == "I" or nextCh == "s" or nextCh == "c" then
				local n, nxt = readDigits(fmt, i, len)
				i = nxt
				if nextCh ~= "c" then
					addAligned(0, n or (if nextCh == "s" then 8 else 4))
				end
			end
		end
	end
	return total
end

local function build(
	rl: ResourceLimits,
	deps: ResourceLimitsDeps
): (
	{ [unknown]: unknown },
	{ [string]: unknown }?,
	{ [string]: unknown }?,
	{ [string]: unknown }?,
	{ [string]: unknown }?,
	{ [string]: unknown }?
)
	local chargeMemory, checkActiveTimeout, getActiveModuleContext, rlWrappedToRaw, roProxyData =
		deps.chargeMemory, deps.checkActiveTimeout, deps.getActiveModuleContext, deps.rlWrappedToRaw, deps.roProxyData

	local maxStr, maxTbl, maxBuf = rl.maxStringLength, rl.maxTableSize, rl.maxBufferSize
	local maxPat, maxPatSteps, maxMem = rl.maxPatternLength, rl.maxPatternSteps or 100_000, rl.maxMemoryBytes
	local preStrCap: number? = if maxStr ~= nil and maxMem ~= nil then math.min(maxStr, maxMem) else (maxStr or maxMem)
	local wrappers: { [unknown]: unknown } = {}
	local wrappedString: { [string]: unknown }?, wrappedTable: { [string]: unknown }?, wrappedBuffer: { [string]: unknown }?, wrappedUtf8: { [string]: unknown }?, wrappedOs: { [string]: unknown }? =
		nil, nil, nil, nil, nil

	local function chargeActiveMem(bytes: number)
		if bytes <= 0 then
			return
		end
		local cur = getActiveModuleContext()
		if cur ~= nil and cur.maxMemoryBytes ~= nil then
			chargeMemory(cur, bytes)
		elseif maxMem ~= nil and bytes > maxMem then
			hostError("memory limit exceeded", 0)
		end
	end
	local function checkPreAllocMem(bytes: number)
		if maxMem == nil or bytes <= 0 then
			return
		end
		local cur = getActiveModuleContext()
		if cur ~= nil and cur.maxMemoryBytes ~= nil then
			if cur.memBytes + bytes > cur.maxMemoryBytes then
				cur.budgetAbortErr, cur.interrupted = "memory limit exceeded", true
				hostError("memory limit exceeded", 0)
			end
		elseif bytes > maxMem then
			hostError("memory limit exceeded", 0)
		end
	end
	local function checkPreAllocStr(bytes: number)
		if maxStr ~= nil and bytes > maxStr then
			hostError("string length limit exceeded", 3)
		end
		checkPreAllocMem(bytes)
	end
	local function checkMulOverflow(count: number, unitLen: number)
		if preStrCap ~= nil and unitLen > 0 and count > preStrCap / unitLen then
			if maxStr ~= nil and count > maxStr / unitLen then
				hostError("string length limit exceeded", 3)
			end
			checkPreAllocMem(math.huge)
		end
	end
	local function enforceStrAndMem(res: string, errLvl: number?): string
		if maxStr ~= nil and #res > maxStr then
			hostError("string length limit exceeded", errLvl or 3)
		end
		chargeActiveMem(#res)
		return res
	end
	local function checkActiveBudget()
		local cur = getActiveModuleContext()
		if cur ~= nil then
			checkActiveTimeout(cur)
		end
	end
	local function registerRlFunc(rawFn: unknown, wrapperFn: unknown, funcName: string)
		wrappers[rawFn], rlWrappedToRaw[wrapperFn] = wrapperFn, rawFn
		deps.registerVmWrapper(wrapperFn, funcName)
	end
	local function bindLib(lib: { [string]: unknown }, rawFn: unknown, wrapperFn: unknown, name: string)
		if rawFn ~= nil then
			lib[name] = wrapperFn
			registerRlFunc(rawFn, wrapperFn, name)
		end
	end
	local function getPatternBudget(): PatternBudget
		local cur = getActiveModuleContext()
		return {
			maxPatternLength = maxPat,
			maxPatternSteps = maxPatSteps,
			maxStringLength = maxStr,
			chargeMemory = if (cur ~= nil and cur.maxMemoryBytes ~= nil) or maxMem ~= nil then chargeActiveMem else nil,
			checkTimeout = if cur ~= nil then checkActiveBudget else nil,
		}
	end

	do
		local sLib: { [string]: unknown } = table.clone((string :: unknown) :: { [string]: unknown })
		bindLib(sLib, hFind, function(s: unknown, pat: unknown, init: unknown?, plain: unknown?): ...unknown
			return deps.getPatternMatch().find(s, pat, init, plain, getPatternBudget())
		end, "find")
		bindLib(sLib, hMatch, function(s: unknown, pat: unknown, init: unknown?): ...unknown
			return deps.getPatternMatch().match(s, pat, init, getPatternBudget())
		end, "match")
		bindLib(sLib, hGmatch, function(s: unknown, pat: unknown): ...unknown
			return deps.getPatternMatch().gmatch(s, pat, getPatternBudget())
		end, "gmatch")
		local function guardedGsub(s: unknown, pat: unknown, repl: unknown, n: unknown?): (string, number)
			if repl ~= nil and (type(repl) == "function" or type(repl) == "table") then
				repl = deps.wrapExtractedValue(repl, wrappers)
			end
			local tstate = deps.getActiveThreadState(coroutine.running())
			if tstate ~= nil then
				tstate.nonYieldableDepth += 1
				local ok, r1, r2 = hostPcall(deps.getPatternMatch().gsub, s, pat, repl, n, getPatternBudget())
				tstate.nonYieldableDepth -= 1
				if not ok then
					hostError(r1, 0)
				end
				return r1 :: string, r2 :: number
			end
			return deps.getPatternMatch().gsub(s, pat, repl, n, getPatternBudget())
		end
		bindLib(sLib, hGsub, guardedGsub, "gsub")
		wrappers[deps.vmStringGsub] = guardedGsub

		if maxStr ~= nil or maxMem ~= nil then
			bindLib(sLib, hRep, function(s: unknown, n: unknown, sep: unknown?): string
				local sLen = if preStrCap ~= nil then scalarStrLen(s) else nil
				local nNum = if sLen ~= nil and scalarStrLen(n) ~= nil then tonumber(n) else nil
				if sLen ~= nil and nNum ~= nil and nNum >= 1 then
					local reps, sepLen = math.floor(nNum), scalarStrLen(sep) or 0
					checkMulOverflow(reps, sLen)
					checkMulOverflow(reps - 1, sepLen)
					checkPreAllocStr(reps * sLen + (reps - 1) * sepLen)
				end
				return enforceStrAndMem(if sep ~= nil then hRep(s, n, sep) else hRep(s, n))
			end, "rep")

			local function estimateFormatQuotedLen(val: unknown): number
				if type(val) == "string" then
					local s = val :: string
					local qLen = 2 + #s
					for qi = 1, #s do
						local b = string.byte(s, qi) :: number
						if b == 34 or b == 92 or b == 10 or b == 13 or b == 0 then
							qLen += if b == 0 then 3 else 1
						end
					end
					return qLen
				elseif type(val) == "number" or type(val) == "boolean" or val == nil then
					return #tostring(val)
				end
				return 1
			end
			local function estimateFormatFloatLen(val: unknown, wn: number, pn: number, hasPrec: boolean): number
				local minOut = if wn > pn then wn else pn
				local numVal = tonumber(val)
				if numVal == nil or numVal ~= numVal or math.abs(numVal) >= math.huge then
					return minOut
				end
				local absV = math.abs(numVal)
				local intDigits = if absV >= 1 then math.floor(math.log10(absV)) + 1 else 1
				local fracDigits = if hasPrec then (if pn > 0 then 1 + pn else 0) else 7
				return math.max(minOut, intDigits + fracDigits)
			end
			local function precheckFormat(fmt: unknown, args: { [number]: unknown, n: number })
				local fmtStr = if type(fmt) == "string" then fmt :: string else tostring(fmt)
				local fmtLen, totalBound, argIdx, i = #fmtStr, 0, 0, 1
				local cap = preStrCap :: number
				local function stringifyArg(): string
					argIdx += 1
					local val = args[argIdx]
					local tv = type(val)
					local valStr = if tv == "string" then val :: string else tostring(val)
					if tv ~= "string" and tv ~= "number" and tv ~= "boolean" and val ~= nil then
						args[argIdx] = valStr
					end
					return valStr
				end
				while i <= fmtLen do
					local pct = hFind(fmtStr, "%", i, true) :: number?
					if pct == nil then
						checkPreAllocStr(totalBound + fmtLen - i + 1)
						break
					end
					totalBound += pct - i
					checkPreAllocStr(totalBound)
					local pos = pct + 1
					if pos > fmtLen then
						break
					end
					local nxt = string.sub(fmtStr, pos, pos)
					if nxt == "%" or nxt == "*" then
						totalBound += if nxt == "%" then 1 else #stringifyArg()
						checkPreAllocStr(totalBound)
						i = pos + 1
						continue
					end
					while pos <= fmtLen and string.find("-+ #0", string.sub(fmtStr, pos, pos), 1, true) ~= nil do
						pos += 1
					end
					local wVal, wEnd = readDigits(fmtStr, pos, fmtLen)
					pos = wEnd
					local wn, hasPrec, pn = wVal or 0, false, 0
					if wn > cap then
						checkPreAllocStr(wn)
					end
					if pos <= fmtLen and string.sub(fmtStr, pos, pos) == "." then
						hasPrec = true
						local pVal, pEnd = readDigits(fmtStr, pos + 1, fmtLen)
						pos, pn = pEnd, pVal or 0
					end
					local conv = if pos <= fmtLen then string.sub(fmtStr, pos, pos) else ""
					if #conv == 1 and hFind("fFeEgGaAdiuoxX", conv, 1, true) ~= nil then
						if pn > cap then
							checkPreAllocStr(pn)
						end
						argIdx += 1
						local minOut = if conv == "f" or conv == "F"
							then estimateFormatFloatLen(args[argIdx], wn, pn, hasPrec)
							elseif wn > pn then wn
							else pn
						totalBound += math.max(minOut, 1)
					elseif conv == "s" then
						local valStr = stringifyArg()
						totalBound += math.max(wn, if hasPrec and pn < #valStr then pn else #valStr)
					elseif conv == "q" then
						argIdx += 1
						totalBound += math.max(wn, estimateFormatQuotedLen(args[argIdx]))
					else
						if conv == "c" then
							argIdx += 1
						end
						totalBound += if conv == "c" then math.max(wn, 1) else wn
					end
					checkPreAllocStr(totalBound)
					i = if pos <= fmtLen then pos + 1 else fmtLen + 1
				end
			end
			bindLib(sLib, hFormat, function(fmt: unknown, ...: unknown): string
				if preStrCap ~= nil and scalarStrLen(fmt) ~= nil then
					local args = hTPack(...)
					precheckFormat(fmt, args)
					return enforceStrAndMem(hFormat(fmt, table.unpack(args, 1, args.n)))
				end
				return enforceStrAndMem(hFormat(fmt, ...))
			end, "format")

			bindLib(sLib, hChar, function(...: unknown): string
				checkPreAllocStr(select("#", ...))
				local res = hChar(...)
				chargeActiveMem(#res)
				return res
			end, "char")
			bindLib(sLib, hSub, function(...: unknown): string
				return enforceStrAndMem(hSub(...))
			end, "sub")
			for _, pair in { { hUpper, "upper" }, { hLower, "lower" }, { hRev, "reverse" } } :: { { any } } do
				local rawFn = pair[1]
				bindLib(sLib, rawFn, function(s: unknown, ...: unknown): string
					if type(s) == "string" then
						checkPreAllocStr(#(s :: string))
					end
					return enforceStrAndMem(if select("#", ...) == 0 then rawFn(s) else rawFn(s, ...))
				end, pair[2])
			end
			bindLib(sLib, hPack, function(fmt: unknown, ...: unknown): string
				if preStrCap ~= nil and type(fmt) == "string" then
					local args = hTPack(...)
					countPackSpecSize(fmt :: string, args, checkPreAllocStr)
					return enforceStrAndMem(hPack(fmt, table.unpack(args, 1, args.n)))
				end
				return enforceStrAndMem(hPack(fmt, ...))
			end, "pack")
			local function chargeUnpackResults(...: unknown): ...unknown
				local bytes = 0
				for idx = 1, select("#", ...) do
					local v = select(idx, ...)
					if type(v) == "string" then
						local vlen = #(v :: string)
						if maxStr ~= nil and vlen > (maxStr :: number) then
							hostError("string length limit exceeded", 3)
						end
						bytes += vlen
					end
				end
				chargeActiveMem(bytes)
				return ...
			end
			bindLib(sLib, hUnpack, function(...: unknown): ...unknown
				return chargeUnpackResults(hUnpack(...))
			end, "unpack")
		end

		if (maxTbl ~= nil or maxMem ~= nil) and hSplit ~= nil then
			bindLib(sLib, hSplit, function(s: unknown, sep: unknown?): { string }
				if maxTbl ~= nil and scalarStrLen(s) ~= nil and (sep == nil or scalarStrLen(sep) ~= nil) then
					local sStr = if type(s) == "string" then s :: string else tostring(s)
					local sepStr = if sep == nil
						then ","
						elseif type(sep) == "string" then sep :: string
						else tostring(sep)
					if #sepStr == 0 and #sStr > maxTbl then
						hostError("table size limit exceeded", 2)
					elseif #sepStr > 0 and math.floor(#sStr / #sepStr) + 1 > maxTbl then
						local parts, pos = 1, 1
						while true do
							local mStart, mEnd = hFind(sStr, sepStr, pos, true)
							if mStart == nil then
								break
							end
							parts, pos = parts + 1, (mEnd :: number) + 1
							if parts > maxTbl then
								hostError("table size limit exceeded", 2)
							end
						end
					end
				end
				local res = hSplit(s, sep)
				if maxTbl ~= nil and #res > maxTbl then
					hostError("table size limit exceeded", 2)
				end
				if maxMem ~= nil or getActiveModuleContext() ~= nil then
					chargeActiveMem(#res * 16 + 64 + (if type(s) == "string" then #(s :: string) else 0))
				end
				return res
			end, "split")
		end
		table.freeze(sLib)
		wrappedString, wrappers[string], rlWrappedToRaw[sLib] = sLib, sLib, string
	end

	if maxTbl ~= nil or maxStr ~= nil or maxMem ~= nil then
		local tLib: { [string]: unknown } = table.clone((deps.vmTable :: unknown) :: { [string]: unknown })
		if maxTbl ~= nil or maxMem ~= nil then
			local function countKeys(tbl: { [any]: any }, startKey: any, limit: number?, errLevel: number?): number
				local count, k = 0, hostNext(tbl, startKey)
				while k ~= nil do
					count += 1
					if limit ~= nil and count > limit then
						hostError("table size limit exceeded", errLevel or 2)
					end
					k = hostNext(tbl, k)
				end
				return count
			end
			local function truncInt(n: number): number
				return if n >= 0 then math.floor(n) else math.ceil(n)
			end
			bindLib(tLib, hTCreate, function(count: unknown, ...: unknown): { unknown }
				local cntNum = tonumber(count)
				if cntNum ~= nil and maxTbl ~= nil and cntNum > maxTbl then
					hostError("table size limit exceeded", 2)
				end
				local capInt = if cntNum ~= nil and cntNum > 0 then math.floor(cntNum) else 0
				if cntNum ~= nil and cntNum >= 0 and cntNum < math.huge then
					chargeActiveMem(capInt * 16 + 64)
				end
				local tbl = if select("#", ...) >= 1
					then hTCreate(count :: number, (...))
					else hTCreate(count :: number)
				if capInt > 0 then
					createdTableCap[tbl] = capInt
				end
				return tbl
			end, "create")
			local function guardedInsert(list: unknown, ...: unknown)
				if type(list) == "table" then
					if roProxyData[list] ~= nil then
						hostError("attempt to modify a readonly table", 2)
					elseif maxTbl ~= nil then
						local posN = if select("#", ...) >= 2 then tonumber((...)) else nil
						local posInt = if posN ~= nil then truncInt(posN) else nil
						if posInt ~= nil and posInt > maxTbl then
							hostError("table size limit exceeded", 2)
						end
						deps.checkTableSizeForInsert(list :: { [any]: any }, maxTbl, posInt, 2)
					end
					local argc = select("#", ...)
					local val: unknown = if argc >= 2 then select(2, ...) else (...)
					deps.markEnvWriteIfTracked(list :: { [any]: any }, val, false)
				end
				hostTableInsert(list, ...)
				chargeActiveMem(32)
			end
			local function checkMoveLimit(src: unknown, dst: unknown, aInt: number, tInt: number, cnt: number)
				if maxTbl == nil then
					return
				elseif cnt > maxTbl or (tInt >= 1 and tInt + cnt - 1 > maxTbl) then
					hostError("table size limit exceeded", 3)
				elseif type(dst) ~= "table" then
					return
				end
				local dstTbl: { [any]: any } = dst :: any
				local dstArr = rawlen(dstTbl)
				local tailKey: any = if dstArr > 0 and rawget(dstTbl, dstArr) ~= nil then dstArr else nil
				local extra = countKeys(dstTbl, tailKey, maxTbl, 4)
				local projected = extra + (if tInt >= 1 then math.max(dstArr, tInt + cnt - 1) else dstArr + cnt)
				if projected <= maxTbl then
					return
				end
				local existing, srcIsTbl, srcTbl: { [any]: any }, added =
					countKeys(dstTbl, nil, maxTbl, 4), type(src) == "table", src :: any, 0
				for off = 0, cnt - 1 do
					if (not srcIsTbl or rawget(srcTbl, aInt + off) ~= nil) and rawget(dstTbl, tInt + off) == nil then
						added += 1
						if existing + added > maxTbl then
							hostError("table size limit exceeded", 3)
						end
					end
				end
			end
			local function guardedMove(src: unknown, a: unknown, b: unknown, t: unknown, a2: unknown?): { unknown }
				local dst = if a2 ~= nil then a2 else src
				if type(dst) == "table" and roProxyData[dst] ~= nil then
					hostError("attempt to modify a readonly table", 2)
				end
				local aN, bN, tN = tonumber(a), tonumber(b), tonumber(t)
				if aN ~= nil and bN ~= nil and tN ~= nil then
					local aInt, tInt = truncInt(aN), truncInt(tN)
					local cnt = truncInt(bN) - aInt + 1
					if cnt > 0 then
						checkMoveLimit(src, dst, aInt, tInt, cnt)
						chargeActiveMem(cnt * 16)
					end
				end
				local res = if a2 ~= nil then hostTableMove(src, a, b, t, a2) else hostTableMove(src, a, b, t)
				if type(dst) == "table" then
					deps.markEnvWriteIfTracked(dst :: { [any]: any }, nil, true)
				end
				return res
			end
			bindLib(tLib, hostTableInsert, guardedInsert, "insert")
			wrappers[deps.vmTableInsert] = guardedInsert
			bindLib(tLib, hostTableMove, guardedMove, "move")
			wrappers[deps.vmTableMove] = guardedMove
			bindLib(tLib, hTPack, function(...: unknown): { [number]: unknown, n: number }
				local cnt = select("#", ...)
				if maxTbl ~= nil and cnt > maxTbl then
					hostError("table size limit exceeded", 2)
				end
				chargeActiveMem(cnt * 16 + 64)
				return hTPack(...)
			end, "pack")
			bindLib(tLib, hTClone, function(t: unknown): unknown
				if type(t) == "table" then
					local srcTbl: { [any]: any } = t :: any
					local preCap = createdTableCap[srcTbl] or 0
					if maxTbl ~= nil and (rawlen(srcTbl) > maxTbl or preCap > maxTbl) then
						hostError("table size limit exceeded", 2)
					end
					chargeActiveMem(math.max(countKeys(srcTbl, nil, maxTbl) * 32, preCap * 16) + 64)
					local cloned = hTClone(t)
					if preCap > 0 then
						createdTableCap[cloned] = preCap
					end
					return cloned
				end
				return hTClone(t)
			end, "clone")
		end
		local function checkConcatPreAlloc(listTbl: { [any]: any }, sep: unknown?, i: unknown?, j: unknown?)
			local listLen = rawlen(listTbl)
			if maxTbl ~= nil and listLen > maxTbl then
				hostError("table size limit exceeded", 3)
			end
			local iN, jN = if i ~= nil then tonumber(i) else 1, if j ~= nil then tonumber(j) else listLen
			if iN == nil or jN == nil then
				return
			end
			local startIdx, endIdx = math.floor(iN), math.floor(jN)
			local cnt = endIdx - startIdx + 1
			if maxTbl ~= nil and cnt > maxTbl then
				hostError("table size limit exceeded", 3)
			elseif cnt < 1 or (preStrCap == nil and maxTbl ~= nil) then
				return
			end
			local sepLen = scalarStrLen(sep) or 0
			if cnt > 1 then
				checkMulOverflow(cnt - 1, sepLen)
			end
			local totalLen = if cnt > 1 then (cnt - 1) * sepLen else 0
			for idx = startIdx, endIdx do
				if ((idx - startIdx + 1) % 4096) == 0 then
					local cur = getActiveModuleContext()
					if cur ~= nil then
						cur.insnCount += 4096
						checkActiveTimeout(cur)
					end
				end
				local vlen = scalarStrLen(rawget(listTbl, idx))
				if vlen == nil then
					break
				end
				totalLen += vlen
				if preStrCap ~= nil and totalLen > preStrCap then
					checkPreAllocStr(totalLen)
				end
			end
			checkPreAllocMem(totalLen)
		end
		bindLib(tLib, hTConcat, function(list: unknown, sep: unknown?, i: unknown?, j: unknown?): string
			if type(list) == "table" then
				checkConcatPreAlloc(list :: any, sep, i, j)
			end
			return enforceStrAndMem(hTConcat(list, sep, i, j), 2)
		end, "concat")
		table.freeze(tLib)
		wrappedTable, wrappers[table], wrappers[deps.vmTable], rlWrappedToRaw[tLib] = tLib, tLib, tLib, table
	end

	if (maxBuf ~= nil or maxStr ~= nil or maxMem ~= nil) and buffer ~= nil then
		local bLib: { [string]: unknown } = table.clone((buffer :: unknown) :: { [string]: unknown })
		if maxBuf ~= nil or maxMem ~= nil then
			bindLib(bLib, hBufCreate, function(size: unknown): buffer
				local szNum = tonumber(size)
				if szNum ~= nil then
					if maxBuf ~= nil and szNum > maxBuf then
						hostError("buffer size limit exceeded", 2)
					elseif szNum >= 0 and szNum < math.huge then
						checkPreAllocMem(math.floor(szNum) + 32)
					end
				end
				local res = hBufCreate(size :: number)
				if szNum ~= nil and szNum >= 0 and szNum < math.huge then
					chargeActiveMem(math.floor(szNum) + 32)
				end
				return res
			end, "create")
			bindLib(bLib, hBufFrom, function(str: unknown): buffer
				local len = scalarStrLen(str)
				if len ~= nil then
					if maxBuf ~= nil and len > maxBuf then
						hostError("buffer size limit exceeded", 2)
					end
					chargeActiveMem(len + 32)
				end
				return hBufFrom(str :: string)
			end, "fromstring")
		end
		if maxStr ~= nil or maxMem ~= nil then
			bindLib(bLib, hBufRead, function(b: unknown, offset: unknown, count: unknown): string
				local cntNum = tonumber(count)
				if cntNum ~= nil and cntNum > 0 then
					checkPreAllocStr(cntNum)
				end
				return enforceStrAndMem(hBufRead(b :: buffer, offset :: number, count :: number), 2)
			end, "readstring")
			bindLib(bLib, hBufTo, function(b: unknown): string
				if type(b) == "buffer" then
					checkPreAllocStr(buffer.len(b))
				end
				return enforceStrAndMem(hBufTo(b :: buffer), 2)
			end, "tostring")
		end
		table.freeze(bLib)
		wrappedBuffer, wrappers[buffer], rlWrappedToRaw[bLib] = bLib, bLib, buffer
	end

	if
		(maxStr ~= nil or maxMem ~= nil)
		and utf8 ~= nil
		and (hUtf8Char ~= nil or hUtf8Nfd ~= nil or hUtf8Nfc ~= nil)
	then
		local uLib: { [string]: unknown } = table.clone((utf8 :: unknown) :: { [string]: unknown })
		bindLib(uLib, hUtf8Char, function(...: unknown): string
			local argc = select("#", ...)
			if preStrCap ~= nil then
				checkPreAllocStr(argc)
				local totalBytes = 0
				for idx = 1, argc do
					local cp = tonumber((select(idx, ...)))
					if cp ~= nil then
						local icp = math.floor(cp)
						if icp >= 0 and icp <= 0x10FFFF then
							totalBytes += if icp <= 0x7F
								then 1
								elseif icp <= 0x7FF then 2
								elseif icp <= 0xFFFF then 3
								else 4
							if totalBytes > preStrCap then
								checkPreAllocStr(totalBytes)
							end
						end
					end
				end
			end
			return enforceStrAndMem(hUtf8Char(...), 2)
		end, "char")
		for _, pair in { { hUtf8Nfd, true, "nfdnormalize" }, { hUtf8Nfc, false, "nfcnormalize" } } :: { { any } } do
			local rawFn, isExpanding = pair[1], pair[2]
			bindLib(uLib, rawFn, function(s: unknown): string
				if type(s) ~= "string" then
					return rawFn(s)
				end
				local sStr = s :: string
				if isExpanding and maxStr ~= nil and #sStr > maxStr * 4 and hUtf8Graph == nil then
					hostError("string length limit exceeded", 2)
				elseif hUtf8Graph ~= nil and #sStr > 512 then
					local parts: { string }, outBytes, chunkStart, chunkLast = {}, 0, 1, 0
					local function flush()
						local piece = rawFn(string.sub(sStr, chunkStart, chunkLast))
						outBytes += #piece
						if maxStr ~= nil and outBytes > maxStr then
							hostError("string length limit exceeded", 2)
						end
						chargeActiveMem(#piece)
						parts[#parts + 1] = piece
					end
					for first, last in (hUtf8Graph :: any)(sStr) do
						if chunkLast >= chunkStart and (last - chunkStart + 1) > 1024 then
							flush()
							chunkStart = first
						end
						chunkLast = last
					end
					if chunkLast >= chunkStart then
						flush()
					end
					return if #parts == 0 then "" elseif #parts == 1 then parts[1] else table.concat(parts)
				end
				return enforceStrAndMem(rawFn(sStr), 2)
			end, pair[3])
		end
		table.freeze(uLib)
		wrappedUtf8, wrappers[utf8], rlWrappedToRaw[uLib] = uLib, uLib, utf8
	end

	if (maxStr ~= nil or maxMem ~= nil) and os ~= nil and hOsDate ~= nil then
		local oLib: { [string]: unknown } = table.clone((os :: unknown) :: { [string]: unknown })
		bindLib(oLib, hOsDate, function(fmtArg: unknown?, timeArg: unknown?): unknown
			if preStrCap ~= nil and scalarStrLen(fmtArg) ~= nil then
				local fmtStr = if type(fmtArg) == "string" then fmtArg :: string else tostring(fmtArg)
				if fmtStr ~= "*t" and fmtStr ~= "!*t" then
					local fmtLen, isUtc = #fmtStr, string.sub(fmtStr, 1, 1) == "!"
					local idx, litBytes, estOut, tokenCounts: { [string]: number } = if isUtc then 2 else 1, 0, 0, {}
					while idx <= fmtLen do
						local pct = hFind(fmtStr, "%", idx, true) :: number?
						local gap = (pct or fmtLen + 1) - idx
						litBytes, estOut = litBytes + gap, estOut + gap
						if litBytes > preStrCap then
							checkPreAllocStr(litBytes)
						end
						if pct == nil or pct == fmtLen then
							if pct == fmtLen then
								litBytes, estOut = litBytes + 1, estOut + 1
							end
							break
						end
						local nextCh = string.sub(fmtStr, pct + 1, pct + 1)
						if nextCh == "%" then
							litBytes, estOut = litBytes + 1, estOut + 1
							if litBytes > preStrCap then
								checkPreAllocStr(litBytes)
							end
						else
							tokenCounts[nextCh] = (tokenCounts[nextCh] or 0) + 1
							estOut += if hFind("cABZrxXab", nextCh, 1, true) ~= nil then 64 else 16
						end
						idx = pct + 2
					end
					if estOut > preStrCap then
						local exactLen, utcPrefix = litBytes, if isUtc then "!" else ""
						for tok, count in tokenCounts do
							local okS, outS = hostPcall(hOsDate, utcPrefix .. "%" .. tok, timeArg)
							exactLen += count * (if okS and type(outS) == "string" then #(outS :: string) else 16)
							if exactLen > preStrCap then
								checkPreAllocStr(exactLen)
							end
						end
					end
				end
			end
			local res = if timeArg ~= nil
				then hOsDate(fmtArg, timeArg)
				elseif fmtArg ~= nil then hOsDate(fmtArg)
				else hOsDate()
			if type(res) == "string" then
				return enforceStrAndMem(res :: string, 2)
			elseif type(res) == "table" then
				chargeActiveMem(512)
			end
			return res
		end, "date")
		table.freeze(oLib)
		wrappedOs, wrappers[os], rlWrappedToRaw[oLib] = oLib, oLib, os
	end
	if maxStr ~= nil or maxMem ~= nil then
		registerRlFunc(hTostring, function(...: unknown): string
			if select("#", ...) == 0 then
				return hTostring()
			end
			local v = (...)
			local strRes = hTostring(v)
			if type(strRes) == "string" then
				if maxStr ~= nil and #strRes > maxStr then
					hostError("string length limit exceeded", 0)
				end
				if maxMem ~= nil and type(v) ~= "string" then
					chargeActiveMem(#strRes)
				end
			end
			return strRes
		end, "tostring")
	end
	table.freeze(wrappers)
	return wrappers, wrappedString, wrappedTable, wrappedBuffer, wrappedUtf8, wrappedOs
end

local _, sample = pcall(function()
	error("@", 1)
end)

return table.freeze({
	build = build,
	chunkPrefix = string.match(tostring(sample), "^(.*):%d+: @$") or "",
})
