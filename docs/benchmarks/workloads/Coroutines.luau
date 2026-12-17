--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Coroutines & Protected Calls category (18 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "coroutines", desc = desc, src = src }
end

return {
	w(
		"coroutines/yield-resume",
		"basic coroutine create/resume/yield",
		[=[
return function()
	local co = coroutine.create(function(n)
		for i = 1, n do
			coroutine.yield(i * 2)
		end
		return 77
	end)
	local s = 0
	local ok, v = coroutine.resume(co, 2000)
	while ok do
		s += v
		if coroutine.status(co) == "dead" then
			break
		end
		ok, v = coroutine.resume(co)
	end
	return s
end
]=]
	),
	w(
		"coroutines/wrap-stream",
		"coroutine.wrap generator stream",
		[=[
return function()
	local gen = coroutine.wrap(function(n)
		for i = 1, n do
			coroutine.yield(i * 3 - 1)
		end
		return 0
	end)
	local s = 0
	for i = 1, 2000 do
		s += gen(if i == 1 then 2000 else nil)
	end
	return s
end
]=]
	),
	w(
		"coroutines/ping-pong",
		"two coroutines exchanging values",
		[=[
return function()
	local coA = coroutine.create(function(v)
		for _ = 1, 1000 do
			v = coroutine.yield((v * 3 + 1) % 65521)
		end
		return v
	end)
	local coB = coroutine.create(function(v)
		for _ = 1, 1000 do
			v = coroutine.yield((v * 5 + 2) % 65521)
		end
		return v
	end)
	local v = 1
	for _ = 1, 1000 do
		local ok1, r1 = coroutine.resume(coA, v)
		assert(ok1)
		local ok2, r2 = coroutine.resume(coB, r1)
		assert(ok2)
		v = r2
	end
	return v
end
]=]
	),
	w(
		"coroutines/round-robin",
		"round-robin cooperative task scheduler",
		[=[
return function()
	local tasks = {}
	for t = 1, 16 do
		tasks[t] = coroutine.create(function()
			local acc = t
			for step = 1, 80 do
				acc = (acc + step * t) % 10007
				coroutine.yield(acc)
			end
			return acc
		end)
	end
	local total = 0
	local alive = #tasks
	while alive > 0 do
		alive = 0
		for i = 1, #tasks do
			local co = tasks[i]
			if coroutine.status(co) ~= "dead" then
				local ok, val = coroutine.resume(co)
				assert(ok)
				total = (total + val) % 1000003
				if coroutine.status(co) ~= "dead" then
					alive += 1
				end
			end
		end
	end
	return total
end
]=]
	),
	w(
		"coroutines/create-short",
		"creating and draining many short coroutines",
		[=[
return function()
	local s = 0
	for i = 1, 800 do
		local co = coroutine.create(function(x)
			coroutine.yield(x + 1)
			return x * 2
		end)
		local _, a = coroutine.resume(co, i)
		local _, b = coroutine.resume(co)
		s += a + b
	end
	return s
end
]=]
	),
	w(
		"coroutines/multival-yield",
		"yielding and resuming 4 values",
		[=[
return function()
	local co = coroutine.create(function()
		local a, b, c, d = 1, 2, 3, 4
		for i = 1, 1200 do
			a, b, c, d = coroutine.yield(a + i, b + 1, c + 2, d + 3)
		end
		return a + b + c + d
	end)
	local s = 0
	local ok, a, b, c, d = coroutine.resume(co)
	for _ = 1, 1200 do
		assert(ok)
		s = (s + a + b + c + d) % 1000003
		ok, a, b, c, d = coroutine.resume(co, a % 97, b % 97, c % 97, d % 97)
	end
	return s
end
]=]
	),
	w(
		"coroutines/nested-yield",
		"yielding across 4 nested function frames",
		[=[
return function()
	local function f4(x) return coroutine.yield(x + 1) end
	local function f3(x) return f4(x + 2) end
	local function f2(x) return f3(x + 3) end
	local function f1(x) return f2(x + 4) end
	local co = coroutine.create(function()
		local v = 0
		for i = 1, 1200 do
			v = f1(i)
		end
		return v
	end)
	local s = 0
	for i = 1, 1200 do
		local ok, v = coroutine.resume(co, i)
		assert(ok)
		s += v
	end
	return s
end
]=]
	),
	w(
		"coroutines/yielding-iter",
		"for-in loop over yielding iterator",
		[=[
return function()
	local co = coroutine.create(function()
		local function gen()
			local i = 0
			return function()
				i += 1
				if i > 1000 then return nil end
				coroutine.yield(i)
				return i * 2
			end
		end
		local sum = 0
		for v in gen() do
			sum += v
		end
		return sum
	end)
	local s = 0
	while coroutine.status(co) ~= "dead" do
		local ok, v = coroutine.resume(co)
		assert(ok)
		s += v
	end
	return s
end
]=]
	),
	w(
		"coroutines/tree-walk",
		"recursive coroutine tree generator",
		[=[
return function()
	local function makeTree(depth, val)
		if depth == 0 then
			return { v = val }
		end
		return {
			v = val,
			l = makeTree(depth - 1, val * 2),
			r = makeTree(depth - 1, val * 2 + 1),
		}
	end
	local tree = makeTree(9, 1)
	local function walk(node)
		if not node then return end
		walk(node.l)
		coroutine.yield(node.v)
		walk(node.r)
	end
	local co = coroutine.create(function()
		walk(tree)
		return 0
	end)
	local s = 0
	while coroutine.status(co) ~= "dead" do
		local ok, v = coroutine.resume(co)
		assert(ok)
		s = (s + v) % 1000003
	end
	return s
end
]=]
	),
	w(
		"coroutines/pcall-ok",
		"pcall fast path without errors",
		[=[
return function()
	local function work(a, b)
		return (a * 3 + b) % 65521
	end
	local s = 0
	for i = 1, 3500 do
		local ok, v = pcall(work, s, i)
		if ok then
			s = v
		end
	end
	return s
end
]=]
	),
	w(
		"coroutines/pcall-throw",
		"pcall catching thrown errors",
		[=[
return function()
	local function maybeFail(i)
		if i % 2 == 0 then
			error("boom", 0)
		end
		return i * 3
	end
	local s = 0
	for i = 1, 1000 do
		local ok, v = pcall(maybeFail, i)
		if ok then
			s += v
		else
			s += #v
		end
	end
	return s
end
]=]
	),
	w(
		"coroutines/xpcall-handler",
		"xpcall with custom error handler",
		[=[
return function()
	local function handler(e)
		return "handled:" .. tostring(e)
	end
	local function maybeFail(i)
		if i % 3 == 0 then
			error("e", 0)
		end
		return i
	end
	local s = 0
	for i = 1, 1000 do
		local ok, v = xpcall(maybeFail, handler, i)
		s += if ok then v else #v
	end
	return s
end
]=]
	),
	w(
		"coroutines/pcall-nested",
		"4-level nested pcall unwinding",
		[=[
return function()
	local function inner(i)
		if i % 4 == 0 then
			error("inner", 0)
		end
		return i + 7
	end
	local s = 0
	for i = 1, 800 do
		local ok, v = pcall(function()
			local ok2, v2 = pcall(function()
				local ok3, v3 = pcall(inner, i)
				if not ok3 then return 1 end
				return v3 + 2
			end)
			return if ok2 then v2 else 0
		end)
		if ok then
			s += v
		end
	end
	return s
end
]=]
	),
	w(
		"coroutines/pcall-inside-co",
		"pcall error recovery inside coroutine",
		[=[
return function()
	local co = coroutine.create(function()
		local s = 0
		for i = 1, 600 do
			local ok, v = pcall(function()
				if i % 5 == 0 then error("x", 0) end
				return i * 2
			end)
			s += if ok then v else 1
			if i % 10 == 0 then
				coroutine.yield(s)
			end
		end
		return s
	end)
	local last = 0
	while coroutine.status(co) ~= "dead" do
		local ok, v = coroutine.resume(co)
		assert(ok)
		last = v
	end
	return last
end
]=]
	),
	w(
		"coroutines/status-running",
		"coroutine.status and isyieldable queries",
		[=[
return function()
	local co = coroutine.create(function()
		local s = 0
		for i = 1, 2000 do
			if coroutine.isyieldable() and coroutine.running() ~= nil then
				s += i % 7
			end
			if i % 50 == 0 then
				coroutine.yield(s)
			end
		end
		return s
	end)
	local last = 0
	while coroutine.status(co) ~= "dead" do
		local ok, v = coroutine.resume(co)
		assert(ok)
		last = v
	end
	return last
end
]=]
	),
	w(
		"coroutines/pipeline-3stage",
		"3-stage producer/filter/consumer coroutines",
		[=[
return function()
	local producer = coroutine.create(function()
		for i = 1, 900 do
			coroutine.yield(i)
		end
	end)
	local filter = coroutine.create(function()
		while true do
			local ok, v = coroutine.resume(producer)
			if not ok or v == nil then return end
			if v % 3 ~= 0 then
				coroutine.yield(v * 2)
			end
		end
	end)
	local s = 0
	while true do
		local ok, v = coroutine.resume(filter)
		if not ok or v == nil then break end
		s += v
	end
	return s
end
]=]
	),
	w(
		"coroutines/resume-error",
		"catching coroutine runtime error via resume",
		[=[
return function()
	local s = 0
	for i = 1, 500 do
		local co = coroutine.create(function(x)
			if x % 2 == 0 then
				error("fail", 0)
			end
			return x * 5
		end)
		local ok, v = coroutine.resume(co, i)
		s += if ok then v else #v
	end
	return s
end
]=]
	),
	w(
		"coroutines/pcall-multret",
		"pcall preserving multiple return values",
		[=[
return function()
	local function trio(x)
		return x, x + 1, x * 2
	end
	local s = 0
	for i = 1, 3000 do
		local ok, a, b, c = pcall(trio, i)
		if ok then
			s += a + b + c
		end
	end
	return s
end
]=]
	),
}
