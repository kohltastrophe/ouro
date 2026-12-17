--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Closures category (20 workloads).
-- Every created closure is genuinely called or escaped (zero dead closures).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "closures", desc = desc, src = src }
end

return {
	w(
		"closures/counter-mut",
		"mutable single-upvalue counter",
		[=[
return function()
	local total = 0
	for i = 1, 3500 do
		local x = i
		local function bump(d)
			x += d
			return x
		end
		total += bump(2) + bump(5)
	end
	return total
end
]=]
	),
	w(
		"closures/val-upvalue",
		"immutable value-captured upvalues",
		[=[
return function()
	local total = 0
	for i = 1, 4000 do
		local a, b = i, i * 2 + 1
		local function eval(x)
			return a * x + b
		end
		total = (total + eval(3)) % 1000003
	end
	return total
end
]=]
	),
	w(
		"closures/shared-pair",
		"pair of closures sharing mutable state",
		[=[
return function()
	local total = 0
	for i = 1, 2500 do
		local v = i
		local function inc(d)
			v += d
		end
		local function get()
			return v
		end
		inc(3)
		inc(7)
		total += get()
	end
	return total
end
]=]
	),
	w(
		"closures/curried-3",
		"three-level curried closures",
		[=[
return function()
	local function add3(a)
		return function(b)
			return function(c)
				return a + b * 2 + c * 3
			end
		end
	end
	local s = 0
	for i = 1, 2000 do
		s += add3(i)(i + 1)(i + 2)
	end
	return s
end
]=]
	),
	w(
		"closures/escape-array",
		"escaping closures stored and invoked",
		[=[
return function()
	local fns = table.create(1200)
	for i = 1, 1200 do
		local k = i * 3 + 1
		fns[i] = function(x)
			return x + k
		end
	end
	local s = 0
	for r = 1, 4 do
		for i = 1, 1200 do
			s = (s + fns[i](r)) % 1000003
		end
	end
	return s
end
]=]
	),
	w(
		"closures/compose",
		"function composition pipeline",
		[=[
return function()
	local function compose(f, g)
		return function(x)
			return f(g(x))
		end
	end
	local pipeline = compose(
		function(x) return x * 3 + 1 end,
		compose(function(x) return x + 7 end, function(x) return x % 97 end)
	)
	local s = 0
	for i = 1, 5000 do
		s += pipeline(i)
	end
	return s
end
]=]
	),
	w(
		"closures/memoize",
		"closure-backed memoization table",
		[=[
return function()
	local function memo(fn)
		local cache = {}
		return function(x)
			local v = cache[x]
			if v == nil then
				v = fn(x)
				cache[x] = v
			end
			return v
		end
	end
	local f = memo(function(n)
		return (n * n + 3 * n + 1) % 65521
	end)
	local s = 0
	for i = 1, 6000 do
		s = (s + f(i % 256)) % 1000003
	end
	return s
end
]=]
	),
	w(
		"closures/event-bus",
		"listener list subscribe and emit",
		[=[
return function()
	local listeners = {}
	local acc = 0
	for i = 1, 16 do
		local w = i
		listeners[i] = function(v)
			acc = (acc + v * w) % 1000003
		end
	end
	for e = 1, 400 do
		for i = 1, #listeners do
			listeners[i](e)
		end
	end
	return acc
end
]=]
	),
	w(
		"closures/state-machine",
		"closure-based finite state machine",
		[=[
return function()
	local function makeFsm()
		local state = 0
		return function(input)
			if state == 0 then
				state = if input % 2 == 0 then 1 else 2
				return state + 1
			elseif state == 1 then
				state = if input % 3 == 0 then 2 else 0
				return state + 3
			else
				state = if input % 5 == 0 then 0 else 1
				return state + 5
			end
		end
	end
	local fsm = makeFsm()
	local s = 0
	for i = 1, 6000 do
		s += fsm(i)
	end
	return s
end
]=]
	),
	w(
		"closures/iter-factory",
		"closure-based stateful iterator",
		[=[
return function()
	local function range(a, b, step)
		local cur = a - step
		return function()
			cur += step
			if cur <= b then
				return cur
			end
			return nil
		end
	end
	local s = 0
	for _ = 1, 20 do
		for v in range(1, 400, 1) do
			s = (s + v * 3) % 1000003
		end
	end
	return s
end
]=]
	),
	w(
		"closures/deep-upvals",
		"4-level nested upvalue chain",
		[=[
return function()
	local a = 1
	local function l1()
		local b = 2
		return function()
			local c = 3
			return function()
				local d = 4
				return function(x)
					a = (a + 1) % 97
					b = (b + 2) % 97
					c = (c + 3) % 97
					d = (d + 4) % 97
					return a + b + c + d + x
				end
			end
		end
	end
	local fn = l1()()()
	local s = 0
	for i = 1, 5000 do
		s += fn(i % 13)
	end
	return s
end
]=]
	),
	w(
		"closures/dupclosure-reuse",
		"zero-upvalue closure prototype reuse",
		[=[
return function()
	local function apply(arr, fn)
		local s = 0
		for i = 1, #arr do
			s += fn(arr[i])
		end
		return s
	end
	local arr = table.create(60)
	for i = 1, 60 do
		arr[i] = i
	end
	local total = 0
	for _ = 1, 150 do
		total += apply(arr, function(x)
			return x * 2 + 1
		end)
	end
	return total
end
]=]
	),
	w(
		"closures/close-upvals-loop",
		"close upvalues at block exit each iteration",
		[=[
return function()
	local fns = {}
	for i = 1, 600 do
		local x = i
		local y = i * 2
		fns[i] = function(z)
			x += z
			return x + y
		end
	end
	local s = 0
	for i = 1, 600 do
		s += fns[i](1) + fns[i](2)
	end
	return s
end
]=]
	),
	w(
		"closures/partial-apply",
		"partial application binding two arguments",
		[=[
return function()
	local function bind2(fn, a, b)
		return function(c)
			return fn(a, b, c)
		end
	end
	local function poly(a, b, x)
		return a * x * x + b * x + 1
	end
	local s = 0
	for i = 1, 2000 do
		local f = bind2(poly, i % 7 + 1, i % 5 + 2)
		s = (s + f(3) + f(5)) % 1000003
	end
	return s
end
]=]
	),
	w(
		"closures/recursive-closure",
		"recursive local closure with upvalue",
		[=[
return function()
	local scale = 3
	local function sumDown(n)
		if n <= 0 then
			return 0
		end
		return (n * scale) + sumDown(n - 1)
	end
	local s = 0
	for i = 1, 250 do
		s = (s + sumDown(i % 35)) % 1000003
	end
	return s
end
]=]
	),
	w(
		"closures/filter-predicate",
		"closure predicate filtering",
		[=[
return function()
	local arr = table.create(1000)
	for i = 1, 1000 do
		arr[i] = i
	end
	local function countIf(t, pred)
		local c = 0
		for i = 1, #t do
			if pred(t[i]) then
				c += 1
			end
		end
		return c
	end
	local total = 0
	for k = 2, 10 do
		total += countIf(arr, function(v)
			return v % k == 0
		end)
	end
	return total
end
]=]
	),
	w(
		"closures/accumulator-bank",
		"bank of stateful accumulator closures",
		[=[
return function()
	local bank = table.create(32)
	for i = 1, 32 do
		local sum = i
		bank[i] = function(v)
			sum = (sum + v) % 65521
			return sum
		end
	end
	local out = 0
	for i = 1, 5000 do
		out = (out + bank[(i % 32) + 1](i)) % 1000003
	end
	return out
end
]=]
	),
	w(
		"closures/thunk-lazy",
		"lazy evaluated cached thunks",
		[=[
return function()
	local function lazy(fn)
		local ready, val = false, nil
		return function()
			if not ready then
				val = fn()
				ready = true
			end
			return val
		end
	end
	local thunks = table.create(300)
	for i = 1, 300 do
		local k = i
		thunks[i] = lazy(function()
			return k * k + k
		end)
	end
	local s = 0
	for _ = 1, 15 do
		for i = 1, 300 do
			s += thunks[i]()
		end
	end
	return s
end
]=]
	),
	w(
		"closures/middleware-chain",
		"nested middleware wrapper chain",
		[=[
return function()
	local function wrap(nextFn, delta)
		return function(x)
			return nextFn(x + delta)
		end
	end
	local fn = function(x)
		return x * 2
	end
	for i = 1, 6 do
		fn = wrap(fn, i)
	end
	local s = 0
	for i = 1, 1200 do
		s += fn(i)
	end
	return s
end
]=]
	),
	w(
		"closures/upval-swap",
		"mutating multiple upvalues via tuple swap",
		[=[
return function()
	local a, b = 1, 2
	local function fibStep()
		a, b = b, (a + b) % 1000003
		return a
	end
	local s = 0
	for _ = 1, 8000 do
		s = (s + fibStep()) % 1000003
	end
	return s
end
]=]
	),
}
