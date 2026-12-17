--!strict
--!optimize 2
--!native
-- Zero-allocation scalar-state Luau 0.750 lexer for Ouro's compile pipeline.
-- Returns `(kind, startOff, endOff, startLine, endLine, strIdOrNum)` with zero token-table writes.

const Eof = 0
const Dot2 = 261
const Dot3 = 262
const SkinnyArrow = 263
const DoubleColon = 264
const FloorDiv = 265
const InterpStringBegin = 266
const InterpStringMid = 267
const InterpStringEnd = 268
const InterpStringSimple = 269
const SubAssign = 271
const DivAssign = 273
const FloorDivAssign = 274
const ConcatAssign = 277
const RawString = 278
const QuotedString = 279
const Number = 280
const Name = 281
const Attribute = 284
const AttributeOpen = 285
const BrokenString = 286
const BrokenComment = 287
const BrokenUnicode = 288
const BrokenInterpDoubleBrace = 289
const ReservedAnd = 291
const ReservedFunction = 299

-- Character classification tables (256-byte buffers for single-instruction native lookups)
const CHAR_MASK = buffer.create(256) -- 1=ws, 2=digit, 4=alpha/_
const NAME_TAIL = buffer.create(256) -- 1=alnum/_
const HEX_VAL = buffer.create(256) -- 0..15, 255=invalid
const SCAN_CLASS = buffer.create(256)
const EQ_PAIR = buffer.create(256)
const QUOTE_STOP = buffer.create(256)

buffer.fill(HEX_VAL, 0, 255, 256)
buffer.fill(SCAN_CLASS, 128, 13, 128)

for c = 65, 90 do
	buffer.writeu8(CHAR_MASK, c, 4)
	buffer.writeu8(NAME_TAIL, c, 1)
	buffer.writeu8(SCAN_CLASS, c, 1)
	buffer.writeu8(CHAR_MASK, c + 32, 4)
	buffer.writeu8(NAME_TAIL, c + 32, 1)
	buffer.writeu8(SCAN_CLASS, c + 32, 1)
	if c <= 70 then
		buffer.writeu8(HEX_VAL, c, c - 55)
		buffer.writeu8(HEX_VAL, c + 32, c - 55)
	end
end
buffer.writeu8(CHAR_MASK, 95, 4)
buffer.writeu8(NAME_TAIL, 95, 1)
buffer.writeu8(SCAN_CLASS, 95, 1)
for c = 48, 57 do
	buffer.writeu8(CHAR_MASK, c, 2)
	buffer.writeu8(NAME_TAIL, c, 1)
	buffer.writeu8(HEX_VAL, c, c - 48)
	buffer.writeu8(SCAN_CLASS, c, 2)
end
for idx = 1, 6 do
	buffer.writeu8(CHAR_MASK, string.byte("\t\n\v\f\r ", idx), 1)
end
for idx, cls in { 3, 4, 4, 5, 6, 0, 7, 8, 9, 9, 10, 11, 12 } do
	buffer.writeu8(SCAN_CLASS, string.byte("\0\"'-. [`{}/:@", idx), cls)
end
for idx, eqId in { 14, 16, 19, 20, 1, 2, 3, 4 } do
	local b = string.byte("+*%^=<>~", idx)
	buffer.writeu8(EQ_PAIR, b, eqId)
	buffer.writeu8(SCAN_CLASS, b, 14)
end
for idx = 1, 7 do
	buffer.writeu8(QUOTE_STOP, string.byte("\0\n\r\\\"'`", idx), 1)
end

const RESERVED_WORDS = {
	"and",
	"break",
	"do",
	"else",
	"elseif",
	"end",
	"false",
	"for",
	"function",
	"if",
	"in",
	"local",
	"nil",
	"not",
	"or",
	"repeat",
	"return",
	"then",
	"true",
	"until",
	"while",
}

const KEYWORD_PACKED: { [number]: number } = {}
for idx, w in RESERVED_WORDS do
	local tok = ReservedAnd + idx - 1
	if #w <= 6 then
		local key, mult = 0, 1
		for j = 1, #w do
			key += string.byte(w, j) * mult
			mult *= 256
		end
		KEYWORD_PACKED[key] = -tok
	end
end
table.freeze(KEYWORD_PACKED)

const ESCAPES: { [number]: string } = table.freeze({
	[97] = "\a",
	[98] = "\b",
	[102] = "\f",
	[110] = "\n",
	[114] = "\r",
	[116] = "\t",
	[118] = "\v",
})

-- Reusable scalar lexer state
local srcStr: string = ""
local srcBuf: buffer = buffer.create(256)
local srcBufCap: number = 256
local srcLen: number = 0
local pos: number = 0 -- 0-based byte offset
local line: number = 0 -- 0-based line index
local header: boolean = true
local braceTop: number = 0
local braceStack: { boolean } = {}
local shortMap: { [number]: number } = {}
for k, v in KEYWORD_PACKED do
	shortMap[k] = v
end
local shortKeys: { number } = table.create(256) :: any
local shortKeyCount: number = 0
local strArr: { string } = {}
local strByName: { [string]: number } = {}
local strCount: number = 0
local lineStarts: { number } = { 0 }
local hotcomments: { any } = {}
local numOut: number = 0
local numValid: boolean = true
local strOut: string = ""

local function internString(s: string): number
	local id = strByName[s]
	if id ~= nil then
		return id
	end
	strCount += 1
	strArr[strCount] = s
	strByName[s] = strCount
	return strCount
end

local function reset(
	source: string,
	outStrings: { string },
	outStrByName: { [string]: number },
	outLineStarts: { number },
	outHotcomments: { any }
)
	local len = #source
	if len + 4 > srcBufCap then
		local cap = srcBufCap
		while len + 4 > cap do
			cap *= 2
		end
		srcBuf = buffer.create(cap)
		srcBufCap = cap
	end
	buffer.writestring(srcBuf, 0, source)
	buffer.writeu8(srcBuf, len, 0)
	buffer.writeu8(srcBuf, len + 1, 0)
	buffer.writeu8(srcBuf, len + 2, 0)
	buffer.writeu8(srcBuf, len + 3, 0)

	srcStr = source
	srcLen = len
	pos = 0
	line = 0
	header = true
	braceTop = 0
	if shortKeyCount > 0 then
		if shortKeyCount > 512 then
			table.clear(shortMap)
			for k, v in KEYWORD_PACKED do
				shortMap[k] = v
			end
		else
			for i = 1, shortKeyCount do
				shortMap[shortKeys[i]] = nil
			end
		end
		shortKeyCount = 0
	end
	strArr = outStrings
	strByName = outStrByName
	strCount = 0
	lineStarts = outLineStarts
	lineStarts[1] = 0
	hotcomments = outHotcomments
	numOut = 0
	numValid = true
	strOut = ""
end

local function getStringCount(): number
	return strCount
end

local function getNumVal(): (number, boolean)
	return numOut, numValid
end

local function getStrVal(): string
	return strOut
end

local function utf8Encode(c: number): string?
	if c < 128 then
		return string.char(c)
	elseif c < 2048 then
		return string.char(192 + bit32.rshift(c, 6), 128 + bit32.band(c, 63))
	elseif c < 65536 then
		return string.char(224 + bit32.rshift(c, 12), 128 + bit32.band(bit32.rshift(c, 6), 63), 128 + bit32.band(c, 63))
	elseif c < 1114112 then
		return string.char(
			240 + bit32.rshift(c, 18),
			128 + bit32.band(bit32.rshift(c, 12), 63),
			128 + bit32.band(bit32.rshift(c, 6), 63),
			128 + bit32.band(c, 63)
		)
	end
	return nil
end

local function skipLongSeparator(): number
	local p = pos
	local delim = buffer.readu8(srcBuf, p)
	p += 1
	local count = 0
	while buffer.readu8(srcBuf, p) == 61 do
		p += 1
		count += 1
	end
	pos = p
	return if buffer.readu8(srcBuf, p) == delim then count else -count - 1
end

local function readLongString(sep: number, isComment: boolean): boolean
	local p = pos + 1
	local buf = srcBuf
	local c = buffer.readu8(buf, p)
	if c == 13 and buffer.readu8(buf, p + 1) == 10 then
		p += 2
		line += 1
		lineStarts[line + 1] = p
	elseif c == 10 then
		p += 1
		line += 1
		lineStarts[line + 1] = p
	end
	local contentStart = p
	while true do
		c = buffer.readu8(buf, p)
		if c == 0 then
			if p >= srcLen then
				pos = p
				return false
			end
			p += 1
		elseif c == 10 then
			p += 1
			line += 1
			lineStarts[line + 1] = p
		elseif c == 13 then
			p += 1
			if buffer.readu8(buf, p) == 10 then
				p += 1
			end
			line += 1
			lineStarts[line + 1] = p
		elseif c == 93 then
			local endPos = p
			pos = p
			if skipLongSeparator() == sep then
				pos += 1
				if not isComment then
					local raw = string.sub(srcStr, contentStart + 1, endPos)
					if string.find(raw, "\r\n", 1, true) ~= nil then
						raw = string.gsub(raw, "\r\n", "\n")
					end
					strOut = raw
				end
				return true
			end
			p = pos
		else
			p += 1
		end
	end
end

local function decodeEscapes(first0: number, last0: number): string?
	local buf = srcBuf
	local pieces: { string } = {}
	local p, run = first0, first0
	while p < last0 do
		local c = buffer.readu8(buf, p)
		if c ~= 92 then
			p += 1
			continue
		end
		if p > run then
			pieces[#pieces + 1] = string.sub(srcStr, run + 1, p)
		end
		p += 1
		if p >= last0 then
			return nil
		end
		c = buffer.readu8(buf, p)
		if c == 0 then
			return nil
		end
		p += 1
		local val: string? = nil
		if c == 10 or c == 13 then
			val = "\n"
			if c == 13 and p < last0 and buffer.readu8(buf, p) == 10 then
				p += 1
			end
		elseif c == 122 then
			while p < last0 and buffer.readu8(CHAR_MASK, buffer.readu8(buf, p)) == 1 do
				p += 1
			end
			val = ""
		elseif c == 120 then
			local a = if p + 1 < last0 then buffer.readu8(HEX_VAL, buffer.readu8(buf, p)) else 255
			local b = if p + 1 < last0 then buffer.readu8(HEX_VAL, buffer.readu8(buf, p + 1)) else 255
			if a <= 15 and b <= 15 then
				val = string.char(bit32.lshift(a, 4) + b)
			end
			p += 2
		elseif c == 117 then
			if p + 2 >= last0 or buffer.readu8(buf, p) ~= 123 then
				return nil
			end
			p += 1
			local code, cnt = 0, 0
			while p < last0 and buffer.readu8(buf, p) ~= 125 and cnt < 16 do
				local h = buffer.readu8(HEX_VAL, buffer.readu8(buf, p))
				if h > 15 then
					return nil
				end
				code = (code * 16 + h) % 4294967296
				cnt += 1
				p += 1
			end
			if cnt == 0 or p >= last0 or buffer.readu8(buf, p) ~= 125 then
				return nil
			end
			p += 1
			val = utf8Encode(code)
		elseif c >= 48 and c <= 57 then
			local d = c - 48
			for _ = 1, 2 do
				if p < last0 then
					local nc = buffer.readu8(buf, p)
					if nc >= 48 and nc <= 57 then
						d = d * 10 + (nc - 48)
						p += 1
					else
						break
					end
				end
			end
			val = if d <= 255 then string.char(d) else nil
		else
			val = ESCAPES[c] or string.char(c)
		end
		if val == nil then
			return nil
		end
		pieces[#pieces + 1] = val :: string
		run = p
	end
	if run < last0 then
		pieces[#pieces + 1] = string.sub(srcStr, run + 1, last0)
	end
	return table.concat(pieces)
end

local function scanQuotedString(delim: number, simpleTok: number, interpTok: number): number
	local buf = srcBuf
	local p = pos
	local contentStart = p
	local hasEscape = false
	while true do
		local c = buffer.readu8(buf, p)
		if c == delim then
			local contentEnd = p
			pos = p + 1
			if hasEscape then
				local dec = decodeEscapes(contentStart, contentEnd)
				if dec == nil then
					return BrokenString
				end
				strOut = dec
			else
				strOut = string.sub(srcStr, contentStart + 1, contentEnd)
			end
			return simpleTok
		elseif c == 0 then
			if p >= srcLen then
				pos = p
				return BrokenString
			end
			p += 1
		elseif c == 10 or c == 13 then
			pos = p
			return BrokenString
		elseif c == 92 then
			hasEscape = true
			p += 1
			local nc = buffer.readu8(buf, p)
			if nc == 0 and p >= srcLen then
				pos = p
				return BrokenString
			elseif nc == 10 then
				p += 1
				line += 1
				lineStarts[line + 1] = p
			elseif nc == 13 then
				p += 1
				if buffer.readu8(buf, p) == 10 then
					p += 1
				end
				line += 1
				lineStarts[line + 1] = p
			elseif nc == 122 then
				p += 1
				while true do
					local wc = buffer.readu8(buf, p)
					if wc == 10 then
						p += 1
						line += 1
						lineStarts[line + 1] = p
					elseif wc == 13 then
						p += 1
						if buffer.readu8(buf, p) == 10 then
							p += 1
						end
						line += 1
						lineStarts[line + 1] = p
					elseif buffer.readu8(CHAR_MASK, wc) == 1 then
						p += 1
					else
						break
					end
				end
			else
				p += 1
			end
		elseif delim == 96 and c == 123 then
			if buffer.readu8(buf, p + 1) == 123 then
				pos = p + 2
				return BrokenInterpDoubleBrace
			end
			local contentEnd = p
			pos = p + 1
			braceTop += 1
			braceStack[braceTop] = true
			if hasEscape then
				local dec = decodeEscapes(contentStart, contentEnd)
				if dec == nil then
					return BrokenString
				end
				strOut = dec
			else
				strOut = string.sub(srcStr, contentStart + 1, contentEnd)
			end
			return interpTok
		else
			p += 1
		end
	end
end

local function scanNumberSlow(startPos: number): number
	local buf = srcBuf
	local p = startPos
	local c = buffer.readu8(buf, p)
	local hasUnderscore = false
	while true do
		if (c >= 48 and c <= 57) or c == 46 or c == 95 then
			if c == 95 then
				hasUnderscore = true
			end
			p += 1
		elseif c == 101 or c == 69 then
			p += 1
			local sc = buffer.readu8(buf, p)
			if sc == 43 or sc == 45 then
				p += 1
			end
		elseif buffer.readu8(CHAR_MASK, c) == 4 then
			p += 1
		else
			break
		end
		c = buffer.readu8(buf, p)
	end
	pos = p
	local raw = string.sub(srcStr, startPos + 1, p)
	local clean = if hasUnderscore then string.gsub(raw, "_", "") else raw
	local n: number? = nil
	if string.byte(clean, 1) == 48 then
		local b2 = string.byte(clean, 2)
		if b2 == 120 or b2 == 88 then
			local body = string.sub(clean, 3)
			if #body > 0 and string.find(body, "^[0-9a-fA-F]+$") ~= nil then
				n = tonumber(body, 16)
			end
		elseif b2 == 98 or b2 == 66 then
			local body = string.sub(clean, 3)
			if #body > 0 and string.find(body, "^[01]+$") ~= nil then
				n = tonumber(body, 2)
			end
		else
			n = tonumber(clean)
		end
	else
		n = tonumber(clean)
	end
	if n ~= nil then
		numOut = n
		numValid = true
	else
		numOut = 0
		numValid = false
	end
	return Number
end

local function scanComment(startPos: number, startLine: number): boolean
	local buf = srcBuf
	local p = startPos + 2
	if buffer.readu8(buf, p) == 91 then
		pos = p
		local sep = skipLongSeparator()
		if sep >= 0 then
			return readLongString(sep, true)
		end
		p = pos
	end
	local isHot = buffer.readu8(buf, p) == 33
	local hotStart = p + 1
	while true do
		local c = buffer.readu8(buf, p)
		if c == 0 and p >= srcLen then
			break
		elseif c == 10 or c == 13 then
			break
		end
		p += 1
	end
	if isHot then
		local content = string.sub(srcStr, hotStart + 1, p)
		hotcomments[#hotcomments + 1] = {
			header = header,
			content = content,
			start = startPos,
			finish = p,
			line = startLine,
		}
	end
	pos = p
	return true
end

local function nextToken(): (number, number, number, number, number, number)
	local buf = srcBuf
	while true do
		local p = pos
		local c = buffer.readu8(buf, p)
		-- Fast whitespace skip
		if c == 32 then
			p += 1
			c = buffer.readu8(buf, p)
		end
		if c <= 32 and c ~= 0 then
			while c == 32 or c == 9 or (c >= 11 and c <= 13) do
				if c == 13 then
					p += 1
					if buffer.readu8(buf, p) == 10 then
						p += 1
					end
					line += 1
					lineStarts[line + 1] = p
					c = buffer.readu8(buf, p)
				else
					p += 1
					c = buffer.readu8(buf, p)
				end
			end
			if c == 10 then
				while true do
					if c == 32 or c == 9 or c == 11 or c == 12 then
						p += 1
					elseif c == 10 then
						p += 1
						line += 1
						lineStarts[line + 1] = p
					elseif c == 13 then
						p += 1
						if buffer.readu8(buf, p) == 10 then
							p += 1
						end
						line += 1
						lineStarts[line + 1] = p
					else
						break
					end
					c = buffer.readu8(buf, p)
				end
			end
		end

		local startLine = line
		local cls = buffer.readu8(SCAN_CLASS, c)

		-- Fast path 1: Identifier / Keyword (hottest token class)
		if cls == 1 then
			local q = p + 1
			while buffer.readu8(NAME_TAIL, buffer.readu8(buf, q)) ~= 0 do
				q += 1
			end
			pos = q
			header = false
			local len = q - p
			if len <= 6 then
				local packed = if len == 1
					then c
					elseif len == 2 then buffer.readu16(buf, p)
					elseif len == 3 then buffer.readu16(buf, p) + buffer.readu8(buf, p + 2) * 65536
					elseif len == 4 then buffer.readu32(buf, p)
					elseif len == 5 then buffer.readu32(buf, p) + buffer.readu8(buf, p + 4) * 4294967296
					else buffer.readu32(buf, p) + buffer.readu16(buf, p + 4) * 4294967296
				local id = shortMap[packed]
				if id ~= nil then
					if id > 0 then
						return Name, p, q, startLine, startLine, id
					else
						return -id, p, q, startLine, startLine, 0
					end
				end
				local s = string.sub(srcStr, p + 1, q)
				local newId = internString(s)
				shortMap[packed] = newId
				shortKeyCount += 1
				shortKeys[shortKeyCount] = packed
				return Name, p, q, startLine, startLine, newId
			elseif len == 8 and buffer.readu32(buf, p) == 0x636E7566 and buffer.readu32(buf, p + 4) == 0x6E6F6974 then
				return ReservedFunction, p, q, startLine, startLine, 0
			else
				local s = string.sub(srcStr, p + 1, q)
				return Name, p, q, startLine, startLine, internString(s)
			end
		-- Fast path 2: Single-char punctuation (and `{`/`}` when not in interpolation)
		elseif cls == 0 or (cls == 9 and braceTop == 0) then
			pos = p + 1
			header = false
			return c, p, p + 1, startLine, startLine, 0
		-- Fast path 3: `=`, `+`, `*`, `%`, `^`, `<`, `>`, `~`, `:`
		elseif cls == 14 or cls == 11 then
			local n1 = buffer.readu8(buf, p + 1)
			header = false
			if cls == 14 and n1 == 61 then
				pos = p + 2
				return 256 + buffer.readu8(EQ_PAIR, c), p, p + 2, startLine, startLine, 0
			elseif cls == 11 and n1 == 58 then
				pos = p + 2
				return DoubleColon, p, p + 2, startLine, startLine, 0
			else
				pos = p + 1
				return c, p, p + 1, startLine, startLine, 0
			end
		-- Fast path 4: Numbers
		elseif cls == 2 then
			header = false
			local numVal = c - 48
			local q = p + 1
			local lim = p + 15
			local nc = buffer.readu8(buf, q)
			while nc >= 48 and nc <= 57 and q < lim do
				numVal = numVal * 10 + (nc - 48)
				q += 1
				nc = buffer.readu8(buf, q)
			end
			if q < lim and nc ~= 46 and nc ~= 95 and buffer.readu8(CHAR_MASK, nc) ~= 4 then
				pos = q
				numOut = numVal
				numValid = true
				return Number, p, q, startLine, startLine, 0
			end
			local tk = scanNumberSlow(p)
			return tk, p, pos, startLine, startLine, 0
		-- Slow paths: EOF, strings, comments, dots, brackets, interp, `/`, `@`, unicode
		elseif cls == 3 then
			if p >= srcLen then
				pos = p
				return Eof, p, p, startLine, startLine, 0
			end
			-- Embedded NUL byte
			pos = p + 1
			header = false
			return 0, p, p + 1, startLine, startLine, 0
		elseif cls == 5 then -- '-'
			local n1 = buffer.readu8(buf, p + 1)
			if n1 == 45 then
				if not scanComment(p, startLine) then
					header = false
					return BrokenComment, p, pos, startLine, line, 0
				end
				continue
			end
			header = false
			if n1 == 61 then
				pos = p + 2
				return SubAssign, p, p + 2, startLine, startLine, 0
			elseif n1 == 62 then
				pos = p + 2
				return SkinnyArrow, p, p + 2, startLine, startLine, 0
			else
				pos = p + 1
				return 45, p, p + 1, startLine, startLine, 0
			end
		elseif cls == 4 then -- '"' or "'"
			header = false
			pos = p + 1
			local tk = scanQuotedString(c, QuotedString, QuotedString)
			return tk, p, pos, startLine, line, 0
		elseif cls == 6 then -- '.'
			header = false
			local n1 = buffer.readu8(buf, p + 1)
			if n1 >= 48 and n1 <= 57 then
				local tk = scanNumberSlow(p)
				return tk, p, pos, startLine, startLine, 0
			elseif n1 == 46 then
				local n2 = buffer.readu8(buf, p + 2)
				if n2 == 46 then
					pos = p + 3
					return Dot3, p, p + 3, startLine, startLine, 0
				elseif n2 == 61 then
					pos = p + 3
					return ConcatAssign, p, p + 3, startLine, startLine, 0
				else
					pos = p + 2
					return Dot2, p, p + 2, startLine, startLine, 0
				end
			else
				pos = p + 1
				return 46, p, p + 1, startLine, startLine, 0
			end
		elseif cls == 7 then -- '['
			header = false
			pos = p
			local sep = skipLongSeparator()
			if sep >= 0 then
				if readLongString(sep, false) then
					return RawString, p, pos, startLine, line, 0
				end
				return BrokenString, p, pos, startLine, line, 0
			elseif sep == -1 then
				pos = p + 1
				return 91, p, p + 1, startLine, startLine, 0
			else
				return BrokenString, p, pos, startLine, line, 0
			end
		elseif cls == 8 then -- '`'
			header = false
			pos = p + 1
			local tk = scanQuotedString(96, InterpStringSimple, InterpStringBegin)
			return tk, p, pos, startLine, line, 0
		elseif cls == 9 then -- '{' or '}' inside interpolation
			header = false
			pos = p + 1
			if c == 123 then
				braceTop += 1
				braceStack[braceTop] = false
				return 123, p, p + 1, startLine, startLine, 0
			else
				local isInterp = braceStack[braceTop]
				braceTop -= 1
				if isInterp then
					local tk = scanQuotedString(96, InterpStringEnd, InterpStringMid)
					return tk, p, pos, startLine, line, 0
				end
				return 125, p, p + 1, startLine, startLine, 0
			end
		elseif cls == 10 then -- '/'
			header = false
			local n1 = buffer.readu8(buf, p + 1)
			if n1 == 47 then
				if buffer.readu8(buf, p + 2) == 61 then
					pos = p + 3
					return FloorDivAssign, p, p + 3, startLine, startLine, 0
				else
					pos = p + 2
					return FloorDiv, p, p + 2, startLine, startLine, 0
				end
			elseif n1 == 61 then
				pos = p + 2
				return DivAssign, p, p + 2, startLine, startLine, 0
			else
				pos = p + 1
				return 47, p, p + 1, startLine, startLine, 0
			end
		elseif cls == 12 then -- '@'
			header = false
			local n1 = buffer.readu8(buf, p + 1)
			if n1 == 91 then
				pos = p + 2
				return AttributeOpen, p, p + 2, startLine, startLine, 0
			end
			local q = p + 1
			if buffer.readu8(CHAR_MASK, n1) == 4 then
				q += 1
				while buffer.readu8(NAME_TAIL, buffer.readu8(buf, q)) ~= 0 do
					q += 1
				end
			end
			pos = q
			local name = string.sub(srcStr, p + 2, q)
			return Attribute, p, q, startLine, startLine, internString(name)
		else -- Non-ASCII UTF-8 error
			header = false
			if c < 192 or c >= 248 then
				pos = p + 1
				return BrokenUnicode, p, p + 1, startLine, startLine, 0
			end
			local size = if c < 224 then 2 elseif c < 240 then 3 else 4
			local q = p + 1
			for _ = 2, size do
				local cb = buffer.readu8(buf, q)
				if cb < 128 or cb >= 192 then
					pos = q
					return BrokenUnicode, p, q, startLine, startLine, 0
				end
				q += 1
			end
			pos = q
			return BrokenUnicode, p, q, startLine, startLine, 0
		end
	end
end

return table.freeze({
	reset = reset,
	nextToken = nextToken,
	internString = internString,
	getStringCount = getStringCount,
	getNumVal = getNumVal,
	getStrVal = getStrVal,
})
