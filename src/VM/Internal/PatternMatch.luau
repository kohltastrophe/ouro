--!strict
-- Pure-Luau step-budgeted Luau 0.750 pattern matcher with O(N) literal fast paths.
-- Upstream Luau is MIT licensed. See ../../LICENSE.md and ../../UPSTREAM.json.

export type PatternBudget = {
	maxPatternLength: number?,
	maxPatternSteps: number?,
	maxStringLength: number?,
	chargeMemory: ((bytes: number) -> ())?,
	checkTimeout: (() -> ())?,
}

local sb, ssub, sfind = string.byte, string.sub, string.find
local typeofFn: (any) -> string = (typeof or type) :: any
local hostError: (any, number?) -> never = error :: any
local MAX_CAPTURES, MAX_CALLS, DEFAULT_MAX_STEPS = 32, 200, 100_000
local CAP_UNFINISHED, CAP_POSITION = -1, -2

local CLASS_MASK_BUF, SPECIALS_BUF = buffer.create(512), buffer.create(256)
local CLASS_LOWER_BIT: { [number]: number }, CLASS_UPPER_BIT: { [number]: number } = {}, {}

do
	local bits = "acdglpsuwzx"
	for i = 1, #bits do
		local b, lo = bit32.lshift(1, i - 1), sb(bits, i)
		CLASS_LOWER_BIT[lo], CLASS_UPPER_BIT[lo - 32] = b, b
	end
	for c = 0, 255 do
		local isLo, isUp, isDig, isGraph =
			c >= 97 and c <= 122, c >= 65 and c <= 90, c >= 48 and c <= 57, c >= 33 and c <= 126
		local isAlnum = isLo or isUp or isDig
		local mask = (if isLo or isUp then 1 else 0)
			+ (if c <= 31 or c == 127 then 2 else 0)
			+ (if isDig then 4 else 0)
			+ (if isGraph then 8 else 0)
			+ (if isLo then 16 else 0)
			+ (if isGraph and not isAlnum then 32 else 0)
			+ (if c == 32 or (c >= 9 and c <= 13) then 64 else 0)
			+ (if isUp then 128 else 0)
			+ (if isAlnum then 256 else 0)
			+ (if c == 0 then 512 else 0)
			+ (if isDig or (c >= 65 and c <= 70) or (c >= 97 and c <= 102) then 1024 else 0)
		buffer.writeu16(CLASS_MASK_BUF, c * 2, mask)
	end
	for i = 1, 10 do
		buffer.writeu8(SPECIALS_BUF, sb("^$*+?.([%-", i), 1)
	end
	buffer.writeu8(SPECIALS_BUF, 41, 2)
end

type MatchState = {
	s: string,
	sLen: number,
	pat: string,
	pLen: number,
	matchDepth: number,
	level: number,
	capInit: { number },
	capLen: { number },
	stepsLeft: number,
	timeoutTick: number,
	checkTimeout: (() -> ())?,
	maxStringLength: number?,
	chargeMemory: ((bytes: number) -> ())?,
}

local function checkStrArg(val: unknown, argIdx: number, fnName: string): string
	if type(val) == "string" or type(val) == "number" then
		return if type(val) == "string" then val :: string else tostring(val)
	end
	hostError(string.format("bad argument #%d to '%s' (string expected, got %s)", argIdx, fnName, typeofFn(val)), 3)
	return ""
end
local function optIntArg(val: unknown, defaultVal: number, argIdx: number, fnName: string): number
	if val == nil then
		return defaultVal
	end
	local n = if type(val) == "number" then val else tonumber(val)
	if n == nil then
		hostError(string.format("bad argument #%d to '%s' (number expected, got %s)", argIdx, fnName, typeofFn(val)), 3)
	end
	local num = n :: number
	if num ~= num or num < -2147483648 or num >= 2147483648 then
		return -2147483648
	end
	return if num < 0 then math.ceil(num) else math.floor(num)
end
@native
local function scanSpecials(pat: string, rejectCloseParen: boolean): boolean
	local pLen = #pat
	if rejectCloseParen and pLen == 0 then
		return false
	end
	for i = 1, pLen do
		local v = buffer.readu8(SPECIALS_BUF, sb(pat, i) :: number)
		if if rejectCloseParen then v ~= 0 else v == 1 then
			return false
		end
	end
	return true
end
@native
local function consumeStep(ms: MatchState)
	ms.stepsLeft -= 1
	if ms.stepsLeft < 0 then
		hostError("pattern complexity limit exceeded", 0)
	end
	ms.timeoutTick += 1
	if ms.timeoutTick >= 4096 then
		ms.timeoutTick = 0
		if ms.checkTimeout ~= nil then
			ms.checkTimeout()
		end
	end
end
@native
local function matchClass(c: number, cl: number): boolean
	local lo = CLASS_LOWER_BIT[cl]
	if lo ~= nil then
		return bit32.btest(buffer.readu16(CLASS_MASK_BUF, c * 2), lo)
	end
	local hi = CLASS_UPPER_BIT[cl]
	return if hi ~= nil then not bit32.btest(buffer.readu16(CLASS_MASK_BUF, c * 2), hi) else cl == c
end

@native
local function classEnd(ms: MatchState, pPos: number): number
	local pat, pLen = ms.pat, ms.pLen
	local c = sb(pat, pPos)
	pPos += 1
	if c == 37 then
		if pPos > pLen then
			hostError("malformed pattern (ends with '%')", 0)
		end
		return pPos + 1
	elseif c == 91 then
		if pPos <= pLen and sb(pat, pPos) == 94 then
			pPos += 1
		end
		local ticks = 0
		while true do
			if pPos > pLen then
				hostError("malformed pattern (missing ']')", 0)
			end
			ticks += 1
			if bit32.band(ticks, 15) == 0 then
				consumeStep(ms)
			end
			local ch = sb(pat, pPos)
			pPos += 1
			if ch == 37 and pPos <= pLen then
				pPos += 1
			end
			if pPos <= pLen and sb(pat, pPos) == 93 then
				return pPos + 1
			end
		end
	end
	return pPos
end

@native
local function matchBracketClass(ms: MatchState, c: number, pat: string, pPos: number, ecPos: number): boolean
	local sig, idx, ticks = true, pPos + 1, 0
	if sb(pat, idx) == 94 then
		sig, idx = false, idx + 1
	end
	while idx < ecPos do
		ticks += 1
		if bit32.band(ticks, 15) == 0 then
			consumeStep(ms)
		end
		local ch = sb(pat, idx)
		if ch == 37 then
			idx += 1
			if matchClass(c, sb(pat, idx)) then
				return sig
			end
		elseif sb(pat, idx + 1) == 45 and idx + 2 < ecPos then
			local hi = sb(pat, idx + 2)
			idx += 2
			if ch <= c and c <= hi then
				return sig
			end
		elseif ch == c then
			return sig
		end
		idx += 1
	end
	return not sig
end

@native
local function singleMatch(ms: MatchState, sPos: number, pPos: number, epPos: number): boolean
	if sPos > ms.sLen then
		return false
	end
	local c, pChar = sb(ms.s, sPos), sb(ms.pat, pPos)
	return if pChar == 46
		then true
		elseif pChar == 37 then matchClass(c, sb(ms.pat, pPos + 1))
		elseif pChar == 91 then matchBracketClass(ms, c, ms.pat, pPos, epPos - 1)
		else pChar == c
end

@native
local function matchBalance(ms: MatchState, sPos: number, pPos: number): number?
	if pPos >= ms.pLen then
		hostError("malformed pattern (missing arguments to '%b')", 0)
	end
	local s, sLen, b, e = ms.s, ms.sLen, sb(ms.pat, pPos), sb(ms.pat, pPos + 1)
	if sPos > sLen or sb(s, sPos) ~= b then
		return nil
	end
	local cont = 1
	for cur = sPos + 1, sLen do
		consumeStep(ms)
		local ch = sb(s, cur)
		if ch == e then
			cont -= 1
			if cont == 0 then
				return cur + 1
			end
		elseif ch == b then
			cont += 1
		end
	end
	return nil
end

@native
local function matchCapture(ms: MatchState, sPos: number, lChar: number): number?
	local idx = lChar - 48
	if idx < 1 or idx > ms.level or ms.capLen[idx] == CAP_UNFINISHED then
		hostError("invalid capture index %" .. tostring(idx), 0)
	end
	local len = ms.capLen[idx]
	if len < 0 or ms.sLen - sPos + 1 < len then
		return nil
	elseif len == 0 then
		return sPos
	end
	consumeStep(ms)
	local s, initPos = ms.s, ms.capInit[idx]
	for k = 0, len - 1 do
		if k > 0 and bit32.band(k, 15) == 0 then
			consumeStep(ms)
		end
		if sb(s, initPos + k) ~= sb(s, sPos + k) then
			return nil
		end
	end
	return sPos + len
end

local matchRec: (ms: MatchState, sPos: number, pPos: number) -> number?
@native
local function maxExpand(ms: MatchState, sPos: number, pPos: number, epPos: number): number?
	local i = 0
	while singleMatch(ms, sPos + i, pPos, epPos) do
		consumeStep(ms)
		i += 1
	end
	while i >= 0 do
		consumeStep(ms)
		local res = matchRec(ms, sPos + i, epPos + 1)
		if res ~= nil then
			return res
		end
		i -= 1
	end
	return nil
end
@native
local function minExpand(ms: MatchState, sPos: number, pPos: number, epPos: number): number?
	while true do
		consumeStep(ms)
		local res = matchRec(ms, sPos, epPos + 1)
		if res ~= nil then
			return res
		elseif singleMatch(ms, sPos, pPos, epPos) then
			sPos += 1
		else
			return nil
		end
	end
end

@native
function matchRec(ms: MatchState, sPos: number, pPos: number): number?
	if ms.matchDepth <= 0 then
		hostError("pattern too complex", 0)
	end
	ms.matchDepth -= 1
	consumeStep(ms)
	local pat, pLen, res: number? = ms.pat, ms.pLen, nil
	while true do
		if pPos > pLen then
			res = sPos
			break
		end
		local pChar = sb(pat, pPos)
		if pChar == 40 then
			local level = ms.level
			if level >= MAX_CAPTURES then
				hostError("too many captures", 0)
			end
			local isPos, slot = sb(pat, pPos + 1) == 41, level + 1
			ms.capInit[slot], ms.capLen[slot], ms.level = sPos, if isPos then CAP_POSITION else CAP_UNFINISHED, slot
			res = matchRec(ms, sPos, pPos + (if isPos then 2 else 1))
			if res == nil then
				ms.level = level
			end
			break
		elseif pChar == 41 then
			local slot = 0
			for lvl = ms.level, 1, -1 do
				if ms.capLen[lvl] == CAP_UNFINISHED then
					slot = lvl
					break
				end
			end
			if slot == 0 then
				hostError("invalid pattern capture", 0)
			end
			ms.capLen[slot] = sPos - ms.capInit[slot]
			res = matchRec(ms, sPos, pPos + 1)
			if res == nil then
				ms.capLen[slot] = CAP_UNFINISHED
			end
			break
		elseif pChar == 36 and pPos == pLen then
			res = if sPos == ms.sLen + 1 then sPos else nil
			break
		elseif pChar == 37 then
			local esc = sb(pat, pPos + 1)
			if esc == 98 then
				local nextS = matchBalance(ms, sPos, pPos + 2)
				if nextS == nil then
					break
				end
				sPos, pPos = nextS, pPos + 4
				continue
			elseif esc == 102 then
				pPos += 2
				if pPos > pLen or sb(pat, pPos) ~= 91 then
					hostError("missing '[' after '%f' in pattern", 0)
				end
				local epPos = classEnd(ms, pPos)
				local prevB, curB =
					if sPos <= 1 then 0 else sb(ms.s, sPos - 1), if sPos > ms.sLen then 0 else sb(ms.s, sPos)
				if
					matchBracketClass(ms, prevB, pat, pPos, epPos - 1)
					or not matchBracketClass(ms, curB, pat, pPos, epPos - 1)
				then
					break
				end
				pPos = epPos
				continue
			elseif esc ~= nil and esc >= 48 and esc <= 57 then
				local nextS = matchCapture(ms, sPos, esc)
				if nextS == nil then
					break
				end
				sPos, pPos = nextS, pPos + 2
				continue
			end
		end
		local epPos = classEnd(ms, pPos)
		local suffix = if epPos <= pLen then sb(pat, epPos) else 0
		if not singleMatch(ms, sPos, pPos, epPos) then
			if suffix == 42 or suffix == 63 or suffix == 45 then
				pPos = epPos + 1
				continue
			end
			break
		elseif suffix == 63 then
			res = matchRec(ms, sPos + 1, epPos + 1)
			if res ~= nil then
				break
			end
			pPos = epPos + 1
		elseif suffix == 43 or suffix == 42 then
			res = maxExpand(ms, if suffix == 43 then sPos + 1 else sPos, pPos, epPos)
			break
		elseif suffix == 45 then
			res = minExpand(ms, sPos, pPos, epPos)
			break
		else
			sPos, pPos = sPos + 1, epPos
		end
	end
	ms.matchDepth += 1
	return res
end

local function newMatchState(s: string, pat: string, budget: PatternBudget?): MatchState
	return {
		s = s,
		sLen = #s,
		pat = pat,
		pLen = #pat,
		matchDepth = MAX_CALLS,
		level = 0,
		capInit = table.create(MAX_CAPTURES, 0),
		capLen = table.create(MAX_CAPTURES, 0),
		stepsLeft = if budget ~= nil and budget.maxPatternSteps ~= nil
			then budget.maxPatternSteps
			else DEFAULT_MAX_STEPS,
		timeoutTick = 0,
		checkTimeout = if budget ~= nil then budget.checkTimeout else nil,
		maxStringLength = if budget ~= nil then budget.maxStringLength else nil,
		chargeMemory = if budget ~= nil then budget.chargeMemory else nil,
	}
end

local function getOneCapture(
	ms: MatchState,
	idx0: number,
	sPos: number,
	ePos: number,
	enforceBudget: boolean?
): string | number
	local initPos, len = sPos, ePos - sPos
	if idx0 < ms.level then
		local slot = idx0 + 1
		initPos, len = ms.capInit[slot], ms.capLen[slot]
		if len == CAP_UNFINISHED then
			hostError("unfinished capture", 0)
		elseif len == CAP_POSITION then
			return initPos
		end
	elseif idx0 ~= 0 then
		hostError("invalid capture index", 0)
	end
	if len <= 0 then
		return ""
	end
	if enforceBudget then
		if ms.maxStringLength ~= nil and len > ms.maxStringLength then
			hostError("string length limit exceeded", 0)
		end
		if ms.chargeMemory ~= nil then
			ms.chargeMemory(len)
		end
	end
	return ssub(ms.s, initPos, initPos + len - 1)
end

local function pushCaptures(ms: MatchState, sPos: number?, ePos: number?, enforceBudget: boolean?): ...any
	local nlevels, sIdx, eIdx = if ms.level == 0 and sPos ~= nil then 1 else ms.level, sPos or 1, ePos or 1
	if nlevels == 0 then
		return
	elseif nlevels == 1 then
		return getOneCapture(ms, 0, sIdx, eIdx, enforceBudget)
	end
	local out = table.create(nlevels)
	for i = 0, nlevels - 1 do
		out[i + 1] = getOneCapture(ms, i, sIdx, eIdx, enforceBudget)
	end
	return table.unpack(out, 1, nlevels)
end

local function checkPatternBudgetLen(patStr: string, budget: PatternBudget?)
	if budget ~= nil and budget.maxPatternLength ~= nil and #patStr > budget.maxPatternLength then
		hostError("pattern length limit exceeded", 3)
	end
end

local function findOrMatchAux(
	isFind: boolean,
	sVal: unknown,
	patVal: unknown,
	initVal: unknown?,
	plainVal: unknown?,
	budget: PatternBudget?
): ...any
	local fnName = if isFind then "find" else "match"
	local sStr, patStr = checkStrArg(sVal, 1, fnName), checkStrArg(patVal, 2, fnName)
	checkPatternBudgetLen(patStr, budget)
	local sLen, init = #sStr, optIntArg(initVal, 1, 3, fnName)
	init = math.max(1, if init < 0 then init + sLen + 1 else init)
	if init > sLen + 1 then
		return nil
	elseif isFind and ((plainVal ~= nil and plainVal ~= false) or scanSpecials(patStr, false)) then
		return sfind(sStr, patStr, init, true)
	elseif not isFind and scanSpecials(patStr, true) then
		return if sfind(sStr, patStr, init, true) ~= nil then patStr else nil
	end
	local anchor = sb(patStr, 1) == 94
	local ms = newMatchState(sStr, if anchor then ssub(patStr, 2) else patStr, budget)
	for s1 = init, if anchor then init else sLen + 1 do
		ms.level, ms.matchDepth = 0, MAX_CALLS
		local res = matchRec(ms, s1, 1)
		if res ~= nil then
			if isFind then
				return s1, res - 1, pushCaptures(ms, nil, nil, true)
			end
			return pushCaptures(ms, s1, res, true)
		end
		if not anchor then
			consumeStep(ms)
		end
	end
	return nil
end

local function gmatch(sVal: unknown, patVal: unknown, budget: PatternBudget?): () -> ...any
	local sStr, patStr = checkStrArg(sVal, 1, "gmatch"), checkStrArg(patVal, 2, "gmatch")
	checkPatternBudgetLen(patStr, budget)
	local curPos, sLen = 1, #sStr
	if scanSpecials(patStr, true) then
		return function(): ...any
			if curPos > sLen then
				return
			end
			local mStart, mEnd = sfind(sStr, patStr, curPos, true)
			if mStart == nil then
				curPos = sLen + 2
				return
			end
			curPos = (mEnd :: number) + 1
			return patStr
		end
	end
	local ms, maxSteps =
		newMatchState(sStr, patStr, budget),
		if budget ~= nil and budget.maxPatternSteps ~= nil then budget.maxPatternSteps else DEFAULT_MAX_STEPS
	return function(): ...any
		local pos = curPos
		ms.timeoutTick, ms.stepsLeft = 0, maxSteps
		while pos <= sLen + 1 do
			ms.level, ms.matchDepth = 0, MAX_CALLS
			local ePos = matchRec(ms, pos, 1)
			if ePos ~= nil then
				curPos = if ePos == pos then ePos + 1 else ePos
				return pushCaptures(ms, pos, ePos, true)
			end
			pos += 1
			consumeStep(ms)
		end
		curPos = sLen + 2
		return
	end
end

local function gsub(
	sVal: unknown,
	patVal: unknown,
	replVal: unknown,
	nVal: unknown?,
	budget: PatternBudget?
): (string, number)
	local sStr, patStr, replType = checkStrArg(sVal, 1, "gsub"), checkStrArg(patVal, 2, "gsub"), type(replVal)
	if replType ~= "number" and replType ~= "string" and replType ~= "function" and replType ~= "table" then
		hostError(
			string.format("bad argument #3 to 'gsub' (string/function/table expected, got %s)", typeofFn(replVal)),
			3
		)
	end
	checkPatternBudgetLen(patStr, budget)
	local sLen = #sStr
	local maxS = optIntArg(nVal, sLen + 1, 4, "gsub")
	local maxStr = if budget ~= nil then budget.maxStringLength else nil
	local chargeMemory = if budget ~= nil then budget.chargeMemory else nil
	local replStr = if replType == "string"
		then replVal :: string
		elseif replType == "number" then tostring(replVal)
		else ""
	local plainRepl = (replType == "string" or replType == "number") and sfind(replStr, "%", 1, true) == nil
	local anchor = sb(patStr, 1) == 94
	local matchPat = if anchor then ssub(patStr, 2) else patStr
	local ms = newMatchState(sStr, matchPat, budget)
	local parts: { string }, partCount, outBytes, count, srcPos = {}, 0, 0, 0, 1

	local function pushOut(piece: string)
		local len = #piece
		if len == 0 then
			return
		end
		outBytes += len
		if maxStr ~= nil and outBytes > maxStr then
			hostError("string length limit exceeded", 0)
		end
		if chargeMemory ~= nil then
			chargeMemory(len)
		end
		partCount += 1
		parts[partCount] = piece
	end
	local function addRepl(sPos: number, ePos: number)
		if replType == "string" or replType == "number" then
			if plainRepl then
				pushOut(replStr)
				return
			end
			local rLen, i, litStart = #replStr, 1, 1
			while i <= rLen do
				consumeStep(ms)
				local pct = sfind(replStr, "%", i, true)
				if pct == nil then
					break
				end
				if pct > litStart then
					pushOut(ssub(replStr, litStart, pct - 1))
				end
				local ch = sb(replStr, pct + 1)
				if ch == 37 then
					pushOut("%")
				elseif ch == 48 then
					pushOut(if ePos > sPos then ssub(sStr, sPos, ePos - 1) else "")
				elseif ch ~= nil and ch >= 49 and ch <= 57 then
					local capVal = getOneCapture(ms, ch - 49, sPos, ePos)
					pushOut(if type(capVal) == "string" then capVal :: string else tostring(capVal))
				else
					hostError("invalid use of '%' in replacement string", 0)
				end
				i, litStart = pct + 2, pct + 2
			end
			if litStart <= rLen then
				pushOut(ssub(replStr, litStart, rLen))
			end
			return
		end
		local res: unknown = if replType == "function"
			then (replVal :: (...any) -> any)(pushCaptures(ms, sPos, ePos, true))
			else (replVal :: { [any]: any })[getOneCapture(ms, 0, sPos, ePos, false)]
		if not res then
			pushOut(if ePos > sPos then ssub(sStr, sPos, ePos - 1) else "")
		elseif type(res) == "string" or type(res) == "number" then
			pushOut(if type(res) == "string" then res :: string else tostring(res))
		else
			hostError("invalid replacement value (a " .. typeofFn(res) .. ")", 0)
		end
	end

	if not anchor and scanSpecials(matchPat, true) then
		local patLen = #matchPat
		while count < maxS and srcPos <= sLen do
			consumeStep(ms)
			local mStart = sfind(sStr, matchPat, srcPos, true)
			if mStart == nil then
				break
			end
			count += 1
			if mStart > srcPos then
				pushOut(ssub(sStr, srcPos, mStart - 1))
			end
			addRepl(mStart, mStart + patLen)
			srcPos = mStart + patLen
		end
	else
		while count < maxS do
			ms.level, ms.matchDepth = 0, MAX_CALLS
			local ePos = matchRec(ms, srcPos, 1)
			if ePos ~= nil then
				count += 1
				addRepl(srcPos, ePos)
			end
			if ePos ~= nil and ePos > srcPos then
				srcPos = ePos
			elseif srcPos <= sLen then
				pushOut(ssub(sStr, srcPos, srcPos))
				srcPos += 1
			else
				break
			end
			if anchor then
				break
			end
			consumeStep(ms)
		end
	end
	if srcPos <= sLen then
		pushOut(ssub(sStr, srcPos, sLen))
	end
	return if partCount == 0 then "" elseif partCount == 1 then parts[1] else table.concat(parts), count
end

local _, sample = pcall(function()
	error("@", 1)
end)
return table.freeze({
	find = function(
		sVal: unknown,
		patVal: unknown,
		initVal: unknown?,
		plainVal: unknown?,
		budget: PatternBudget?
	): ...any
		return findOrMatchAux(true, sVal, patVal, initVal, plainVal, budget)
	end,
	match = function(sVal: unknown, patVal: unknown, initVal: unknown?, budget: PatternBudget?): ...any
		return findOrMatchAux(false, sVal, patVal, initVal, nil, budget)
	end,
	gmatch = gmatch,
	gsub = gsub,
	chunkPrefix = string.match(tostring(sample), "^(.*):%d+: @$") or "",
})
