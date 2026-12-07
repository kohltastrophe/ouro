--!strict
-- Ouro domain property generators built on top of `sert.prop` and `sert.gen`.

local sert = require("@sert")
local sgen = sert.gen

export type Gen<T> = sert.Generator<T>

export type CheckOptions = {
	trials: number?,
	seed: number?,
	maxShrinks: number?,
	maxSize: number?,
}

export type BytecodeMutation = {
	kind: string,
	offset: number,
	value: number,
	bytes: string,
}

local ASCII_PRINTABLE =
	" !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"

local MALFORMED_FRAGS: { string } = {
	"local",
	"export",
	"function",
	"if",
	"then",
	"else",
	"elseif",
	"end",
	"while",
	"do",
	"repeat",
	"until",
	"for",
	"in",
	"return",
	"continue",
	"break",
	"type",
	"declare",
	"extern",
	"class",
	"open",
	"(",
	")",
	"{",
	"}",
	"[",
	"]",
	"<",
	">",
	"<<",
	">>",
	"=",
	"==",
	"~=",
	"::",
	"->",
	"...",
	"..=",
	"//=",
	"?",
	"|",
	"&",
	"a",
	"1",
	"0x",
	"0b101",
	"1e+",
	"1_000",
	'"abc"',
	'"\\z\n"',
	'"\\u{1f600}"',
	'"unterminated',
	"`hi {",
	"`{x}`",
	"`broken",
	"-- comment\n",
	"--[=[block]=]",
	"--[[open",
	"[=[raw]=]",
	"[==[",
	"@native",
	"@noinline",
	"@debugnoinline",
	"@deprecated",
	"@[",
	"\0",
	"\r",
	"\r\n",
	"\n",
	" ",
	"\xe2\x80\x8b",
	"\xff",
}

local PATTERN_ATOMS: { string } = {
	"a",
	"b",
	"1",
	".",
	"%a",
	"%d",
	"%l",
	"%u",
	"%w",
	"%s",
	"%p",
	"%x",
	"%A",
	"%D",
	"[a-c]",
	"[^0-9]",
	"[%a%d_]",
	"%b()",
	"%f[%a]",
	"()",
	"(a+)",
	"(%a)",
	"(%d*)",
}
local PATTERN_QUANTS: { string } = { "", "", "", "*", "+", "-", "?" }
local EXPR_BINOPS: { string } = { "+", "-", "*", "/", "//", "%", "==", "~=", "<", "<=", ">", ">=" }
local EXPR_NUM_LITS: { string } = { "0", "-0", "1", "-1", "2", "3", "7", "-5", "0.5", "1.25", "16" }
local MUTATION_KINDS: { string } = { "truncate", "flip", "overwrite", "insert", "delete" }

local Gen = {
	constant = sgen.constant,
	bool = sgen.bool,
	int = sgen.int,
	map = sgen.map,
	bind = sgen.bind,
	elements = sgen.pick,
	oneOf = sgen.oneOf,
	record = sgen.record,
	array = sgen.list,
	edgeFloat = sgen.boundaryFloat,
	ident = sgen.ident,
	utf8EdgeString = sgen.edgeString,
}

function Gen.asciiString(minLen: number?, maxLen: number?): Gen<string>
	return sgen.string(ASCII_PRINTABLE, minLen or 0, maxLen or 24)
end

function Gen.alphaString(minLen: number?, maxLen: number?): Gen<string>
	return sgen.string("abcdefghijklmnopqrstuvwxyz", minLen or 1, maxLen or 16)
end

function Gen.malformedSource(minFrags: number?, maxFrags: number?): Gen<string>
	return sgen.map(sgen.list(sgen.pick(MALFORMED_FRAGS), minFrags or 1, maxFrags or 14), function(parts)
		return table.concat(parts, " ")
	end)
end

function Gen.luauPattern(minAtoms: number?, maxAtoms: number?): Gen<string>
	local atomGen = sgen.map(sgen.tuple(sgen.pick(PATTERN_ATOMS), sgen.pick(PATTERN_QUANTS)), function(p: { any })
		local atom = p[1] :: string
		local q = p[2] :: string
		if string.sub(atom, 1, 1) == "(" or string.sub(atom, 1, 2) == "%b" or string.sub(atom, 1, 2) == "%f" then
			return atom
		end
		return atom .. q
	end)
	return sgen.map(
		sgen.record({
			leadAnchor = sgen.bool(),
			atoms = sgen.list(atomGen, minAtoms or 1, maxAtoms or 4),
			tailAnchor = sgen.bool(),
		}),
		function(r: { [string]: any }): string
			local body = table.concat(r.atoms :: { string })
			return (if r.leadAnchor then "^" else "") .. body .. (if r.tailAnchor then "$" else "")
		end
	)
end

function Gen.luauArithExpr(maxDepth: number?): Gen<string>
	local depthLimit = maxDepth or 3
	local base = sgen.frequency({
		{ 5, sgen.pick(EXPR_NUM_LITS) },
		{ 2, sgen.pick({ "x", "y", "z" }) },
	})
	return sgen.recursive(base, function(sub: Gen<string>): Gen<string>
		return sgen.frequency({
			{ 3, sgen.pick(EXPR_NUM_LITS) },
			{ 2, sgen.pick({ "x", "y", "z" }) },
			{
				4,
				sgen.map(
					sgen.record({
						op = sgen.pick(EXPR_BINOPS),
						lhs = sub,
						rhs = sub,
					}),
					function(r: { [string]: any }): string
						local op = r.op :: string
						local lhs = r.lhs :: string
						local rhs = r.rhs :: string
						if op == "==" or op == "~=" or op == "<" or op == "<=" or op == ">" or op == ">=" then
							return string.format("(if (%s %s %s) then 1 else 0)", lhs, op, rhs)
						end
						if op == "/" or op == "//" or op == "%" then
							return string.format("((%s) %s ((%s) == 0 and 1 or (%s)))", lhs, op, rhs, rhs)
						end
						return string.format("((%s) %s (%s))", lhs, op, rhs)
					end
				),
			},
			{
				1,
				sgen.map(sub, function(e: string): string
					return string.format("(-(%s))", e)
				end),
			},
		})
	end, depthLimit)
end

function Gen.bytecodeMutation(validBc: string): Gen<BytecodeMutation>
	local len = #validBc
	assert(len >= 2, "Gen.bytecodeMutation requires non-empty bytecode")
	return sgen.map(
		sgen.record({
			kind = sgen.pick(MUTATION_KINDS),
			offset = sgen.int(1, len),
			value = sgen.int(0, 255),
		}),
		function(r: { [string]: any }): BytecodeMutation
			local kind = r.kind :: string
			local off = math.clamp(r.offset :: number, 1, len)
			local val = r.value :: number
			local mutated: string
			if kind == "truncate" then
				mutated = string.sub(validBc, 1, math.max(1, off - 1))
			elseif kind == "flip" then
				local b = string.byte(validBc, off)
				local nb = bit32.bxor(b, if val == 0 then 1 else val)
				mutated = string.sub(validBc, 1, off - 1) .. string.char(nb) .. string.sub(validBc, off + 1)
			elseif kind == "overwrite" then
				mutated = string.sub(validBc, 1, off - 1) .. string.char(val) .. string.sub(validBc, off + 1)
			elseif kind == "insert" then
				mutated = string.sub(validBc, 1, off - 1) .. string.char(val) .. string.sub(validBc, off)
			else
				mutated = string.sub(validBc, 1, off - 1) .. string.sub(validBc, off + 1)
			end
			return {
				kind = kind,
				offset = off,
				value = val,
				bytes = mutated,
			}
		end
	)
end

local function checkRaw<T>(name: string, gen: Gen<T>, predicate: (T) -> any, opts: CheckOptions?): sert.PropResult
	local propOpts: sert.PropOptions = {
		runs = if opts and opts.trials then opts.trials else 40,
		seed = if opts then opts.seed else nil,
		size = if opts and opts.maxSize then opts.maxSize else 24,
		shrinkBudget = if opts and opts.maxShrinks then { tries = opts.maxShrinks } else nil,
	}
	return sert.prop.run(name, function(g: sert.GenContext)
		local val = g:draw(gen)
		local res = predicate(val)
		if res == false then
			error("property predicate returned false", 0)
		end
	end, propOpts)
end

local function check<T>(name: string, gen: Gen<T>, predicate: (T) -> any, opts: CheckOptions?)
	local res = checkRaw(name, gen, predicate, opts)
	if not res.ok then
		error(res.report or string.format("Property '%s' FAILED: %s", name, tostring(res.message)), 2)
	end
end

return table.freeze({
	Gen = table.freeze(Gen),
	checkRaw = checkRaw,
	check = check,
})
