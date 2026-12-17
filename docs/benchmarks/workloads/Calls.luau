--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Calls category (22 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "calls", desc = desc, src = src }
end

return {
	w(
		"calls/direct-0arg",
		"zero-arg local calls",
		[[
return function()
	local n = 0
	local function bump()
		n += 1
		return n
	end
	local s = 0
	for _ = 1, 8000 do
		s += bump()
	end
	return s
end
]]
	),
	w(
		"calls/direct-1arg",
		"one-arg local calls",
		[[
return function()
	local function step(x)
		return (x * 3 + 1) % 997
	end
	local s = 1
	for i = 1, 8000 do
		s = step(s + i)
	end
	return s
end
]]
	),
	w(
		"calls/direct-2arg",
		"two-arg local calls",
		[[
return function()
	local function mix(a, b)
		return (a * 5 + b * 3) % 10007
	end
	local s = 7
	for i = 1, 8000 do
		s = mix(s, i)
	end
	return s
end
]]
	),
	w(
		"calls/direct-3arg",
		"three-arg local calls",
		[[
return function()
	local function fma(a, b, c)
		return (a + b * c) % 65521
	end
	local s = 3
	for i = 1, 8000 do
		s = fma(s, i, 7)
	end
	return s
end
]]
	),
	w(
		"calls/direct-4arg",
		"four-arg local calls",
		[[
return function()
	local function quad(a, b, c, d)
		return (a + b * 2 + c * 3 + d * 5) % 65521
	end
	local s = 1
	for i = 1, 7000 do
		s = quad(s, i, i + 1, i + 2)
	end
	return s
end
]]
	),
	w(
		"calls/direct-6arg",
		"six-arg local calls",
		[[
return function()
	local function hex(a, b, c, d, e, f)
		return (a + b + c + d + e + f) % 65521
	end
	local s = 0
	for i = 1, 6000 do
		s = hex(s, i, i + 1, i + 2, i + 3, i + 4)
	end
	return s
end
]]
	),
	w(
		"calls/multret-2",
		"two-return value calls",
		[[
return function()
	local function split(x)
		return x // 3, x % 3
	end
	local a, b = 0, 0
	for i = 1, 7000 do
		local q, r = split(i * 11 + 5)
		a += q
		b += r
	end
	return a + b * 17
end
]]
	),
	w(
		"calls/multret-4",
		"four-return value calls",
		[[
return function()
	local function unpack4(i)
		return i, i + 1, i * 2, i % 7
	end
	local s = 0
	for i = 1, 6000 do
		local a, b, c, d = unpack4(i)
		s += a - b + c + d
	end
	return s
end
]]
	),
	w(
		"calls/multret-forward",
		"multret pass-through forwarding",
		[[
return function()
	local function leaf(x)
		return x + 1, x * 2, x % 13
	end
	local function mid(x)
		return leaf(x + 3)
	end
	local function sum3(a, b, c)
		return a + b + c
	end
	local s = 0
	for i = 1, 5000 do
		s += sum3(mid(i))
	end
	return s
end
]]
	),
	w(
		"calls/vararg-select",
		"vararg select loop",
		[[
return function()
	local function sumAll(...)
		local n = select("#", ...)
		local s = 0
		for i = 1, n do
			s += select(i, ...)
		end
		return s
	end
	local total = 0
	for i = 1, 2500 do
		total += sumAll(i, i + 1, i + 2, i + 3, i + 4)
	end
	return total
end
]]
	),
	w(
		"calls/vararg-pack",
		"vararg table packing",
		[[
return function()
	local function sumPack(...)
		local t = { ... }
		local s = 0
		for i = 1, #t do
			s += t[i]
		end
		return s
	end
	local total = 0
	for i = 1, 2500 do
		total += sumPack(i, i + 2, i + 4, i + 6)
	end
	return total
end
]]
	),
	w(
		"calls/upvalue-fn",
		"calling through upvalue reference",
		[[
return function()
	local function makeRunner(fn)
		return function(n)
			local s = 0
			for i = 1, n do
				s = fn(s, i)
			end
			return s
		end
	end
	local run = makeRunner(function(a, b)
		return (a + b * 7) % 100003
	end)
	return run(7000)
end
]]
	),
	w(
		"calls/table-dispatch",
		"indexed function table dispatch",
		[[
return function()
	local ops = {
		function(a, b) return a + b end,
		function(a, b) return a - b end,
		function(a, b) return (a * 3 + b) % 10007 end,
		function(a, b) return (a + b * 2) % 10007 end,
	}
	local s = 13
	for i = 1, 6000 do
		s = ops[(i % 4) + 1](s, i)
	end
	return s
end
]]
	),
	w(
		"calls/method-namecall",
		"direct table method namecall",
		[[
return function()
	local acc = {
		val = 1,
		step = function(self, x)
			self.val = (self.val * 3 + x) % 65521
			return self.val
		end,
	}
	local s = 0
	for i = 1, 6000 do
		s += acc:step(i)
	end
	return s
end
]]
	),
	w(
		"calls/fib-recursive",
		"binary recursive fibonacci",
		[[
return function()
	local function fib(n)
		if n < 2 then
			return n
		end
		return fib(n - 1) + fib(n - 2)
	end
	return fib(20)
end
]]
	),
	w(
		"calls/tak-recursive",
		"ternary recursive Takeuchi",
		[[
return function()
	local function tak(x, y, z)
		if y < x then
			return tak(tak(x - 1, y, z), tak(y - 1, z, x), tak(z - 1, x, y))
		end
		return z
	end
	return tak(14, 9, 4)
end
]]
	),
	w(
		"calls/mutual-recursion",
		"even/odd mutual recursion",
		[[
return function()
	local isEven, isOdd
	function isEven(n)
		if n == 0 then return 1 end
		return isOdd(n - 1)
	end
	function isOdd(n)
		if n == 0 then return 0 end
		return isEven(n - 1)
	end
	local s = 0
	for i = 1, 250 do
		s += isEven(i % 45)
	end
	return s
end
]]
	),
	w(
		"calls/higher-order-map",
		"higher-order map and reduce",
		[[
return function()
	local function fold(arr, init, fn)
		local acc = init
		for i = 1, #arr do
			acc = fn(acc, arr[i])
		end
		return acc
	end
	local arr = table.create(1200)
	for i = 1, 1200 do
		arr[i] = (i * 17) % 101
	end
	local total = 0
	for _ = 1, 5 do
		total += fold(arr, 0, function(a, b)
			return (a + b * 3) % 65521
		end)
	end
	return total
end
]]
	),
	w(
		"calls/polymorphic-shapes",
		"polymorphic object method calls",
		[[
return function()
	local objs = {
		{ k = 2, eval = function(self, x) return x * self.k end },
		{ k = 5, eval = function(self, x) return x + self.k end },
		{ k = 3, eval = function(self, x) return (x * self.k) % 97 end },
		{ k = 7, eval = function(self, x) return x - self.k end },
	}
	local s = 0
	for i = 1, 6000 do
		local o = objs[(i % 4) + 1]
		s = (s + o:eval(i)) % 100003
	end
	return s
end
]]
	),
	w(
		"calls/deep-chain",
		"nested 5-frame call chain",
		[[
return function()
	local function f5(x) return x + 1 end
	local function f4(x) return f5(x) + 2 end
	local function f3(x) return f4(x) + 3 end
	local function f2(x) return f3(x) + 4 end
	local function f1(x) return f2(x) + 5 end
	local s = 0
	for i = 1, 2500 do
		s += f1(i)
	end
	return s
end
]]
	),
	w(
		"calls/optional-args",
		"defaulted optional arguments",
		[[
return function()
	local function clampAdd(a, b, lo, hi)
		b = b or 1
		lo = lo or 0
		hi = hi or 1000
		local v = a + b
		if v < lo then return lo end
		if v > hi then return hi end
		return v
	end
	local s = 0
	for i = 1, 5000 do
		s += clampAdd(i % 500) + clampAdd(i % 500, 17) + clampAdd(i % 500, 17, 10, 400)
	end
	return s
end
]]
	),
	w(
		"calls/global-calls",
		"global function invocations",
		[[
return function()
	_G.__ouro_bench_fn = function(a, b)
		return (a + b * 3) % 65521
	end
	local s = 0
	for i = 1, 6000 do
		s = __ouro_bench_fn(s, i)
	end
	_G.__ouro_bench_fn = nil
	return s
end
]]
	),
}
