--!optimize 2
-- MIT License. Original Ouro anti-gaming semantic perturbation pairs (18 pairs).
-- Each pair computes the exact same deterministic result using a benign syntactic/structural
-- perturbation; a non-gamed VM must exhibit no >2.5x performance cliff between base and perturbed.

export type PerturbationPair = {
	id: string,
	desc: string,
	base: string,
	perturbed: string,
}

local function p(id: string, desc: string, base: string, perturbed: string): PerturbationPair
	return { id = id, desc = desc, base = base, perturbed = perturbed }
end

return {
	p(
		"perturb/commute-add",
		"operand order s = s + expr vs s = expr + s",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s = s + (i * 3 - 1) % 97
	end
	return s
end
]=],
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s = (i * 3 - 1) % 97 + s
	end
	return s
end
]=]
	),
	p(
		"perturb/commute-mul",
		"operand order i * 3 vs 3 * i",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s = (s + i * 3) % 1000003
	end
	return s
end
]=],
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s = (s + 3 * i) % 1000003
	end
	return s
end
]=]
	),
	p(
		"perturb/loop-dir",
		"ascending 1..N vs descending N..1 loop",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s += (i * 5) % 97
	end
	return s
end
]=],
		[=[
return function()
	local s = 0
	for i = 20000, 1, -1 do
		s += (i * 5) % 97
	end
	return s
end
]=]
	),
	p(
		"perturb/const-local",
		"inline constant vs local constant",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s = (s + i * 7 + 13) % 997
	end
	return s
end
]=],
		[=[
return function()
	local s, k1, k2, m = 0, 7, 13, 997
	for i = 1, 20000 do
		s = (s + i * k1 + k2) % m
	end
	return s
end
]=]
	),
	p(
		"perturb/global-commute",
		"global update g = g + i vs g = i + g",
		[=[
return function()
	_G.__ouro_p_g = 0
	for i = 1, 8000 do
		__ouro_p_g = __ouro_p_g + (i % 97)
	end
	local r = __ouro_p_g
	_G.__ouro_p_g = nil
	return r
end
]=],
		[=[
return function()
	_G.__ouro_p_g = 0
	for i = 1, 8000 do
		__ouro_p_g = (i % 97) + __ouro_p_g
	end
	local r = __ouro_p_g
	_G.__ouro_p_g = nil
	return r
end
]=]
	),
	p(
		"perturb/record-fields",
		"3-field vs 5-field table update",
		[=[
return function()
	local t = { a = 1, b = 2, c = 3 }
	for i = 1, 10000 do
		t.a = (t.a + t.b + i) % 10007
		t.b = (t.b + t.c) % 10007
	end
	return t.a + t.b + t.c
end
]=],
		[=[
return function()
	local t = { a = 1, b = 2, c = 3, d = 0, e = 0 }
	for i = 1, 10000 do
		t.a = (t.a + t.b + i) % 10007
		t.b = (t.b + t.c) % 10007
	end
	return t.a + t.b + t.c
end
]=]
	),
	p(
		"perturb/ipairs-vs-gen",
		"ipairs(arr) vs generalized for i, v in arr",
		[=[
return function()
	local arr = table.create(2000)
	for i = 1, 2000 do arr[i] = i * 3 end
	local s = 0
	for _ = 1, 8 do
		for i, v in ipairs(arr) do
			s = (s + i + v) % 1000003
		end
	end
	return s
end
]=],
		[=[
return function()
	local arr = table.create(2000)
	for i = 1, 2000 do arr[i] = i * 3 end
	local s = 0
	for _ = 1, 8 do
		for i, v in arr do
			s = (s + i + v) % 1000003
		end
	end
	return s
end
]=]
	),
	p(
		"perturb/if-expr-vs-stat",
		"if-expression vs if-statement branch",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s += if i % 2 == 0 then i else -i
	end
	return s
end
]=],
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		if i % 2 == 0 then
			s += i
		else
			s -= i
		end
	end
	return s
end
]=]
	),
	p(
		"perturb/local-vs-upval-acc",
		"local accumulator vs upvalue accumulator",
		[=[
return function()
	local s = 0
	for i = 1, 12000 do
		s = (s + i * 3) % 1000003
	end
	return s
end
]=],
		[=[
return function()
	local s = 0
	local function run()
		for i = 1, 12000 do
			s = (s + i * 3) % 1000003
		end
	end
	run()
	return s
end
]=]
	),
	p(
		"perturb/temp-split",
		"single expression vs intermediate locals",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s += ((i * 5 + 3) % 97) * 2
	end
	return s
end
]=],
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		local a = i * 5
		local b = a + 3
		local c = b % 97
		s += c * 2
	end
	return s
end
]=]
	),
	p(
		"perturb/direct-vs-method",
		"dot function call vs colon method call",
		[=[
return function()
	local obj = { k = 3 }
	local function eval(self, x)
		return (x * self.k + 1) % 65521
	end
	local s = 0
	for i = 1, 6000 do
		s = (s + eval(obj, i)) % 1000003
	end
	return s
end
]=],
		[=[
return function()
	local obj = {
		k = 3,
		eval = function(self, x)
			return (x * self.k + 1) % 65521
		end,
	}
	local s = 0
	for i = 1, 6000 do
		s = (s + obj:eval(i)) % 1000003
	end
	return s
end
]=]
	),
	p(
		"perturb/forn-vs-while",
		"numeric for vs equivalent while loop",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s = (s + i * 3) % 1000003
	end
	return s
end
]=],
		[=[
return function()
	local s, i = 0, 1
	while i <= 20000 do
		s = (s + i * 3) % 1000003
		i += 1
	end
	return s
end
]=]
	),
	p(
		"perturb/math-import-vs-local",
		"math.abs global import vs cached local",
		[=[
return function()
	local s = 0
	for i = 1, 15000 do
		s += math.abs((i % 100) - 50)
	end
	return s
end
]=],
		[=[
return function()
	local mabs = math.abs
	local s = 0
	for i = 1, 15000 do
		s += mabs((i % 100) - 50)
	end
	return s
end
]=]
	),
	p(
		"perturb/array-read-order",
		"sequential array sum forward vs backward",
		[=[
return function()
	local t = table.create(6000)
	for i = 1, 6000 do t[i] = i % 97 end
	local s = 0
	for i = 1, 6000 do s += t[i] end
	return s
end
]=],
		[=[
return function()
	local t = table.create(6000)
	for i = 1, 6000 do t[i] = i % 97 end
	local s = 0
	for i = 6000, 1, -1 do s += t[i] end
	return s
end
]=]
	),
	p(
		"perturb/closure-1-vs-2-upvals",
		"closure capturing 1 vs 2 locals",
		[=[
return function()
	local total = 0
	local slot = {}
	for i = 1, 3000 do
		local x = i
		slot[1] = function(y)
			x += y
			return x
		end
		local f = slot[1]
		total += f(2) + f(3)
	end
	return total
end
]=],
		[=[
return function()
	local total = 0
	local slot = {}
	for i = 1, 3000 do
		local x, z = i, i % 1
		slot[1] = function(y)
			x += y + z
			return x
		end
		local f = slot[1]
		total += f(2) + f(3)
	end
	return total
end
]=]
	),
	p(
		"perturb/extra-nop-local",
		"extra live local register offset shift",
		[=[
return function()
	local s = 0
	for i = 1, 20000 do
		s = (s + i * 3 - 1) % 97
	end
	return s
end
]=],
		[=[
return function()
	local p1, p2, p3, p4, p5, p6, p7, p8 = 0, 0, 0, 0, 0, 0, 0, 0
	local s = p1 + p2 + p3 + p4 + p5 + p6 + p7 + p8
	for i = 1, 20000 do
		s = (s + i * 3 - 1) % 97
	end
	return s
end
]=]
	),
	p(
		"perturb/string-colon-vs-dot",
		"str:byte(i) namecall vs string.byte(str, i)",
		[=[
return function()
	local text = string.rep("abcdefghij", 100)
	local s = 0
	for i = 1, 1000 do
		s += string.byte(text, i)
	end
	return s
end
]=],
		[=[
return function()
	local text = string.rep("abcdefghij", 100)
	local s = 0
	for i = 1, 1000 do
		s += text:byte(i)
	end
	return s
end
]=]
	),
	p(
		"perturb/fib-branch-flip",
		"fib(n) with n < 2 vs n >= 2 branch polarity",
		[=[
return function()
	local function fib(n)
		if n < 2 then return n end
		return fib(n - 1) + fib(n - 2)
	end
	return fib(19)
end
]=],
		[=[
return function()
	local function fib(n)
		if n >= 2 then
			return fib(n - 1) + fib(n - 2)
		end
		return n
	end
	return fib(19)
end
]=]
	),
}
