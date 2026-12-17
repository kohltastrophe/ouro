--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Tables category (22 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "tables", desc = desc, src = src }
end

return {
	w(
		"tables/array-fill-sum",
		"sequential array write and sum",
		[[
return function()
	local t = table.create(8000)
	for i = 1, 8000 do
		t[i] = (i * 7) % 101
	end
	local s = 0
	for i = 1, 8000 do
		s += t[i]
	end
	return s
end
]]
	),
	w(
		"tables/array-push-pop",
		"table.insert and table.remove stack",
		[[
return function()
	local st = {}
	local s = 0
	for i = 1, 4000 do
		table.insert(st, i)
		if i % 3 == 0 then
			s += table.remove(st)
		end
	end
	while #st > 0 do
		s += table.remove(st)
	end
	return s
end
]]
	),
	w(
		"tables/array-reverse",
		"in-place array reversal swaps",
		[[
return function()
	local n = 3000
	local t = table.create(n)
	for i = 1, n do
		t[i] = i
	end
	for _ = 1, 6 do
		local lo, hi = 1, n
		while lo < hi do
			t[lo], t[hi] = t[hi], t[lo]
			lo += 1
			hi -= 1
		end
	end
	return t[1] + t[1500] * 3 + t[n] * 7
end
]]
	),
	w(
		"tables/array-move",
		"table.move block shifts",
		[[
return function()
	local src = table.create(2000)
	local dst = table.create(2000, 0)
	for i = 1, 2000 do
		src[i] = i % 97
	end
	local s = 0
	for r = 1, 80 do
		table.move(src, 1, 2000, 1, dst)
		s += dst[(r * 19) % 2000 + 1]
	end
	return s
end
]]
	),
	w(
		"tables/array-sort-num",
		"table.sort numeric array",
		[[
return function()
	local n = 1500
	local t = table.create(n)
	local x = 1234567
	for i = 1, n do
		x = (x * 1103515245 + 12345) % 2147483648
		t[i] = x
	end
	table.sort(t)
	return t[1] + t[n // 2] + t[n]
end
]]
	),
	w(
		"tables/array-sort-cmp",
		"table.sort with custom comparator",
		[[
return function()
	local n = 600
	local t = table.create(n)
	for i = 1, n do
		t[i] = { k = (i * 73) % 599, v = i }
	end
	table.sort(t, function(a, b)
		if a.k ~= b.k then
			return a.k < b.k
		end
		return a.v < b.v
	end)
	return t[1].v + t[300].k * 10 + t[n].v
end
]]
	),
	w(
		"tables/dict-fixed-keys",
		"dictionary fixed-field updates",
		[[
return function()
	local rec = { a = 1, b = 2, c = 3, d = 4, e = 5 }
	for i = 1, 8000 do
		rec.a = (rec.a + rec.b + i) % 10007
		rec.b = (rec.b + rec.c) % 10007
		rec.c = (rec.c + rec.d) % 10007
		rec.d = (rec.d + rec.e) % 10007
		rec.e = (rec.e + rec.a) % 10007
	end
	return rec.a + rec.b + rec.c + rec.d + rec.e
end
]]
	),
	w(
		"tables/dict-string-build",
		"dynamic string key insert and lookup",
		[=[
return function()
	local keys = table.create(200)
	for i = 1, 200 do
		keys[i] = "k_" .. tostring(i)
	end
	local map = {}
	for r = 1, 25 do
		for i = 1, 200 do
			local k = keys[i]
			map[k] = (map[k] or 0) + i + r
		end
	end
	local s = 0
	for i = 1, 200 do
		s += map[keys[i]]
	end
	return s
end
]=]
	),
	w(
		"tables/dict-delete-reinsert",
		"hash table delete and reinsert churn",
		[[
return function()
	local map = {}
	local s = 0
	for round = 1, 15 do
		for i = 1, 300 do
			map[i * 13 + 7] = i + round
		end
		for i = 1, 300, 2 do
			s += map[i * 13 + 7]
			map[i * 13 + 7] = nil
		end
		for i = 1, 300, 2 do
			map[i * 13 + 7] = i * 2
		end
	end
	for _, v in pairs(map) do
		s += v
	end
	return s
end
]]
	),
	w(
		"tables/duptable-small",
		"small template literal construction",
		[[
return function()
	local s = 0
	for i = 1, 4000 do
		local p = { x = i, y = i * 2, z = i % 11 }
		s += p.x + p.y - p.z
	end
	return s
end
]]
	),
	w(
		"tables/duptable-wide",
		"8-field template literal construction",
		[[
return function()
	local s = 0
	for i = 1, 2500 do
		local r = { a = i, b = i + 1, c = i + 2, d = i + 3, e = 1, f = 2, g = 3, h = 4 }
		s += r.a + r.d + r.h
	end
	return s
end
]]
	),
	w(
		"tables/nested-path",
		"4-level nested record traversal",
		[[
return function()
	local root = { a = { b = { c = { v = 1 } } } }
	local s = 0
	for i = 1, 8000 do
		root.a.b.c.v = (root.a.b.c.v + i) % 65521
		s += root.a.b.c.v
	end
	return s
end
]]
	),
	w(
		"tables/sparse-int-keys",
		"sparse integer hash lookups",
		[[
return function()
	local map = {}
	for i = 1, 500 do
		map[i * 997] = i * 3 + 1
	end
	local s = 0
	for r = 1, 20 do
		for i = 1, 500 do
			s += map[i * 997] + r
		end
	end
	return s
end
]]
	),
	w(
		"tables/clone-freeze",
		"table.clone and table.freeze cycle",
		[[
return function()
	local base = { a = 10, b = 20, c = 30, d = 40 }
	local s = 0
	for i = 1, 2000 do
		local c = table.clone(base)
		c.a += i
		table.freeze(c)
		s += c.a + c.d
	end
	return s
end
]]
	),
	w(
		"tables/unpack-repack",
		"table.unpack and repack tuples",
		[[
return function()
	local tuples = {}
	for i = 1, 100 do
		tuples[i] = { i, i + 1, i + 2, i + 3 }
	end
	local s = 0
	for r = 1, 40 do
		for i = 1, 100 do
			local a, b, c, d = table.unpack(tuples[i])
			s += a + b + c + d + r
		end
	end
	return s
end
]]
	),
	w(
		"tables/matrix-2d",
		"2D table-of-tables matrix multiply",
		[[
return function()
	local n = 18
	local A, B, C = {}, {}, {}
	for i = 1, n do
		A[i], B[i], C[i] = {}, {}, {}
		for j = 1, n do
			A[i][j] = (i + j) % 7
			B[i][j] = (i * j) % 11
			C[i][j] = 0
		end
	end
	for i = 1, n do
		local ci, ai = C[i], A[i]
		for k = 1, n do
			local aik = ai[k]
			local bk = B[k]
			for j = 1, n do
				ci[j] += aik * bk[j]
			end
		end
	end
	local s = 0
	for i = 1, n do
		for j = 1, n do
			s += C[i][j]
		end
	end
	return s
end
]]
	),
	w(
		"tables/binary-search",
		"sorted array binary search",
		[[
return function()
	local n = 2048
	local arr = table.create(n)
	for i = 1, n do
		arr[i] = i * 3
	end
	local hits = 0
	for q = 1, 1500 do
		local target = ((q * 37) % n + 1) * 3
		local lo, hi = 1, n
		while lo <= hi do
			local mid = (lo + hi) // 2
			local v = arr[mid]
			if v == target then
				hits += mid
				break
			elseif v < target then
				lo = mid + 1
			else
				hi = mid - 1
			end
		end
	end
	return hits
end
]]
	),
	w(
		"tables/table-find",
		"table.find linear probes",
		[[
return function()
	local arr = table.create(64)
	for i = 1, 64 do
		arr[i] = i * 5
	end
	local s = 0
	for i = 1, 2000 do
		local idx = table.find(arr, ((i % 64) + 1) * 5)
		s += idx or 0
	end
	return s
end
]]
	),
	w(
		"tables/table-clear-reuse",
		"table.clear pooled scratch reuse",
		[[
return function()
	local buf = {}
	local s = 0
	for r = 1, 200 do
		table.clear(buf)
		for i = 1, 40 do
			buf[i] = i + r
		end
		for i = 1, 40 do
			s += buf[i]
		end
	end
	return s
end
]]
	),
	w(
		"tables/length-operator",
		"repeated array length checks",
		[[
return function()
	local t = table.create(100, 1)
	local s = 0
	for i = 1, 6000 do
		s += #t + t[(i % 100) + 1]
	end
	return s
end
]]
	),
	w(
		"tables/mixed-array-hash",
		"hybrid array and hash reads",
		[[
return function()
	local t = { 10, 20, 30, 40, tag = 5, scale = 3 }
	local s = 0
	for i = 1, 6000 do
		local idx = (i % 4) + 1
		t[idx] = (t[idx] + t.tag) % 10007
		s += t[idx] * t.scale
	end
	return s
end
]]
	),
	w(
		"tables/rawget-rawset",
		"rawget and rawset bypassing meta",
		[[
return function()
	local t = setmetatable({ a = 1, b = 2 }, {
		__index = function() return 999 end,
		__newindex = function() error("should not fire") end,
	})
	local s = 0
	for i = 1, 5000 do
		local v = rawget(t, "a") + i % 13
		rawset(t, "a", v % 10007)
		s += rawget(t, "a")
	end
	return s
end
]]
	),
}
