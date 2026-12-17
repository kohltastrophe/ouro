--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Loops category (22 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "loops", desc = desc, src = src }
end

return {
	w(
		"loops/forn-unit-step",
		"numeric for step +1",
		[[
return function()
	local s = 0
	for i = 1, 25000 do
		s = (s + i * 3) % 1000003
	end
	return s
end
]]
	),
	w(
		"loops/forn-stride-3",
		"numeric for step +3",
		[[
return function()
	local s = 0
	for i = 1, 60000, 3 do
		s = (s + i) % 1000003
	end
	return s
end
]]
	),
	w(
		"loops/forn-countdown",
		"numeric for negative step -1",
		[[
return function()
	local s = 0
	for i = 25000, 1, -1 do
		s = (s + i * 3) % 1000003
	end
	return s
end
]]
	),
	w(
		"loops/forn-fractional",
		"numeric for fractional step 0.25",
		[[
return function()
	local s = 0
	for x = 0.0, 5000.0, 0.25 do
		s += x
	end
	return math.floor(s)
end
]]
	),
	w(
		"loops/forn-nested-2d",
		"nested 2D numeric loops",
		[[
return function()
	local s = 0
	for i = 1, 160 do
		for j = 1, 160 do
			s = (s + i * j) % 1000003
		end
	end
	return s
end
]]
	),
	w(
		"loops/forn-nested-3d",
		"nested 3D numeric loops",
		[[
return function()
	local s = 0
	for i = 1, 30 do
		for j = 1, 30 do
			for k = 1, 30 do
				s = (s + i + j * 2 + k * 3) % 1000003
			end
		end
	end
	return s
end
]]
	),
	w(
		"loops/forn-branchy",
		"numeric loop with alternating branches",
		[[
return function()
	local s = 0
	for i = 1, 20000 do
		if i % 4 == 0 then
			s += i
		elseif i % 4 == 1 then
			s -= i // 2
		elseif i % 4 == 2 then
			s += (i * 3) % 97
		else
			s += 1
		end
	end
	return s
end
]]
	),
	w(
		"loops/forn-continue-break",
		"numeric loop with continue and break",
		[[
return function()
	local s = 0
	for outer = 1, 200 do
		for inner = 1, 200 do
			if inner % 5 == 0 then
				continue
			end
			s += inner
			if inner > outer then
				break
			end
		end
	end
	return s
end
]]
	),
	w(
		"loops/while-counter",
		"while loop countdown",
		[[
return function()
	local i = 20000
	local s = 0
	while i > 0 do
		s = (s + i * 5) % 1000003
		i -= 1
	end
	return s
end
]]
	),
	w(
		"loops/while-collatz",
		"data-dependent while Collatz steps",
		[[
return function()
	local steps = 0
	for start = 1, 500 do
		local n = start
		while n > 1 do
			if n % 2 == 0 then
				n = n // 2
			else
				n = 3 * n + 1
			end
			steps += 1
		end
	end
	return steps
end
]]
	),
	w(
		"loops/repeat-until",
		"repeat-until convergence loop",
		[[
return function()
	local s = 0
	for k = 1, 2000 do
		local x = k * 13 + 7
		repeat
			x = (x // 2) + (x % 3)
			s += x
		until x <= 5
	end
	return s
end
]]
	),
	w(
		"loops/ipairs-scan",
		"ipairs over dense array",
		[[
return function()
	local arr = table.create(2000)
	for i = 1, 2000 do
		arr[i] = i * 3 - 1
	end
	local s = 0
	for _ = 1, 8 do
		for i, v in ipairs(arr) do
			s = (s + i + v) % 1000003
		end
	end
	return s
end
]]
	),
	w(
		"loops/pairs-array",
		"pairs over dense array",
		[[
return function()
	local arr = table.create(2000)
	for i = 1, 2000 do
		arr[i] = i * 2 + 1
	end
	local s = 0
	for _ = 1, 8 do
		for i, v in pairs(arr) do
			s = (s + i + v) % 1000003
		end
	end
	return s
end
]]
	),
	w(
		"loops/pairs-dict",
		"pairs over string-keyed dictionary",
		[[
return function()
	local dict = {}
	for i = 1, 600 do
		dict["key_" .. tostring(i)] = i * 7
	end
	local s = 0
	for _ = 1, 15 do
		for _, v in pairs(dict) do
			s += v
		end
	end
	return s
end
]]
	),
	w(
		"loops/gen-iter-array",
		"generalized for-in array iteration",
		[[
return function()
	local arr = table.create(2000)
	for i = 1, 2000 do
		arr[i] = i * 5
	end
	local s = 0
	for _ = 1, 8 do
		for i, v in arr do
			s = (s + i + v) % 1000003
		end
	end
	return s
end
]]
	),
	w(
		"loops/gen-iter-dict",
		"generalized for-in dictionary iteration",
		[[
return function()
	local dict = {}
	for i = 1, 600 do
		dict["f" .. tostring(i)] = i * 11
	end
	local s = 0
	for _ = 1, 15 do
		for _, v in dict do
			s += v
		end
	end
	return s
end
]]
	),
	w(
		"loops/custom-iterator",
		"custom stateless iterator function",
		[[
return function()
	local function rangeIter(lim, cur)
		cur += 1
		if cur <= lim then
			return cur, cur * cur
		end
		return nil
	end
	local s = 0
	for _ = 1, 8 do
		for k, v in rangeIter, 1000, 0 do
			s = (s + k + v) % 1000003
		end
	end
	return s
end
]]
	),
	w(
		"loops/iter-metamethod",
		"generalized for with __iter metamethod",
		[[
return function()
	local mt = {
		__iter = function(self)
			local i = 0
			local n = self.n
			return function()
				i += 1
				if i <= n then
					return i, i * 3
				end
				return nil
			end
		end,
	}
	local obj = setmetatable({ n = 800 }, mt)
	local s = 0
	for _ = 1, 8 do
		for k, v in obj do
			s = (s + k + v) % 1000003
		end
	end
	return s
end
]]
	),
	w(
		"loops/next-manual",
		"manual next(t, k) traversal",
		[[
return function()
	local t = {}
	for i = 1, 500 do
		t["e" .. tostring(i)] = i
	end
	local s = 0
	for _ = 1, 12 do
		local k, v = next(t)
		while k ~= nil do
			s += v
			k, v = next(t, k)
		end
	end
	return s
end
]]
	),
	w(
		"loops/sieve-primes",
		"Sieve of Eratosthenes up to 6000",
		[[
return function()
	local n = 6000
	local isPrime = table.create(n, true)
	local count = 0
	for i = 2, n do
		if isPrime[i] then
			count += 1
			for j = i * i, n, i do
				isPrime[j] = false
			end
		end
	end
	return count
end
]]
	),
	w(
		"loops/two-pointer-merge",
		"sorted two-pointer merge scan",
		[[
return function()
	local n = 2000
	local a, b = table.create(n), table.create(n)
	for i = 1, n do
		a[i] = i * 2
		b[i] = i * 2 + 1
	end
	local out = table.create(n * 2)
	local i, j, k = 1, 1, 0
	while i <= n and j <= n do
		k += 1
		if a[i] <= b[j] then
			out[k] = a[i]
			i += 1
		else
			out[k] = b[j]
			j += 1
		end
	end
	while i <= n do k += 1; out[k] = a[i]; i += 1 end
	while j <= n do k += 1; out[k] = b[j]; j += 1 end
	return out[1] + out[n] + out[n * 2]
end
]]
	),
	w(
		"loops/global-accum",
		"loop updating global accumulator",
		[[
return function()
	_G.__ouro_loop_acc = 0
	for i = 1, 8000 do
		__ouro_loop_acc = (__ouro_loop_acc + i * 3) % 1000003
	end
	local out = __ouro_loop_acc
	_G.__ouro_loop_acc = nil
	return out
end
]]
	),
}
