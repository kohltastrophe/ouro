--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Real-world algorithms category (20 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "realworld", desc = desc, src = src }
end

return {
	w(
		"realworld/quicksort",
		"in-place Hoare quicksort on 1200 items",
		[=[
return function()
	local n = 1200
	local a = table.create(n)
	local seed = 42
	for i = 1, n do
		seed = (seed * 1664525 + 1013904223) % 4294967296
		a[i] = seed
	end
	local function qs(lo, hi)
		if lo >= hi then return end
		local pivot = a[(lo + hi) // 2]
		local i, j = lo, hi
		while i <= j do
			while a[i] < pivot do i += 1 end
			while a[j] > pivot do j -= 1 end
			if i <= j then
				a[i], a[j] = a[j], a[i]
				i += 1
				j -= 1
			end
		end
		if lo < j then qs(lo, j) end
		if i < hi then qs(i, hi) end
	end
	qs(1, n)
	return (a[1] + a[n // 2] + a[n]) % 1000003
end
]=]
	),
	w(
		"realworld/mergesort",
		"bottom-up mergesort on 1200 items",
		[=[
return function()
	local n = 1200
	local a, aux = table.create(n), table.create(n)
	local seed = 99
	for i = 1, n do
		seed = (seed * 1103515245 + 12345) % 2147483648
		a[i] = seed
	end
	local width = 1
	while width < n do
		local i = 1
		while i <= n do
			local mid = math.min(i + width - 1, n)
			local hi = math.min(i + 2 * width - 1, n)
			local l, r, k = i, mid + 1, i
			while l <= mid and r <= hi do
				if a[l] <= a[r] then
					aux[k] = a[l]; l += 1
				else
					aux[k] = a[r]; r += 1
				end
				k += 1
			end
			while l <= mid do aux[k] = a[l]; l += 1; k += 1 end
			while r <= hi do aux[k] = a[r]; r += 1; k += 1 end
			for p = i, hi do a[p] = aux[p] end
			i += 2 * width
		end
		width *= 2
	end
	return (a[1] + a[n // 2] + a[n]) % 1000003
end
]=]
	),
	w(
		"realworld/binary-heap",
		"min-heap priority queue push and pop",
		[=[
return function()
	local heap = {}
	local n = 0
	local function push(v)
		n += 1
		heap[n] = v
		local i = n
		while i > 1 do
			local p = i // 2
			if heap[p] <= heap[i] then break end
			heap[p], heap[i] = heap[i], heap[p]
			i = p
		end
	end
	local function pop()
		local top = heap[1]
		heap[1] = heap[n]
		heap[n] = nil
		n -= 1
		local i = 1
		while true do
			local l, r = i * 2, i * 2 + 1
			local sm = i
			if l <= n and heap[l] < heap[sm] then sm = l end
			if r <= n and heap[r] < heap[sm] then sm = r end
			if sm == i then break end
			heap[i], heap[sm] = heap[sm], heap[i]
			i = sm
		end
		return top
	end
	local x = 17
	for _ = 1, 800 do
		x = (x * 48271) % 2147483647
		push(x)
	end
	local s = 0
	for i = 1, 800 do
		s = (s + pop() % 997 * i) % 1000003
	end
	return s
end
]=]
	),
	w(
		"realworld/json-lexer",
		"byte-driven JSON token scanner",
		[=[
return function()
	local doc = string.rep('{"id":1234,"ok":true,"tags":["alpha","beta"],"v":3.14},', 15)
	local len = #doc
	local tokens = 0
	for _ = 1, 4 do
		local i = 1
		while i <= len do
			local b = string.byte(doc, i)
			if b == 34 then
				i += 1
				while i <= len and string.byte(doc, i) ~= 34 do i += 1 end
				i += 1
				tokens += 1
			elseif b >= 48 and b <= 57 then
				while i <= len do
					local c = string.byte(doc, i)
					if (c >= 48 and c <= 57) or c == 46 then i += 1 else break end
				end
				tokens += 1
			elseif (b >= 97 and b <= 122) then
				while i <= len do
					local c = string.byte(doc, i)
					if c >= 97 and c <= 122 then i += 1 else break end
				end
				tokens += 1
			else
				i += 1
				tokens += 1
			end
		end
	end
	return tokens
end
]=]
	),
	w(
		"realworld/expr-eval",
		"recursive-descent arithmetic expression evaluator",
		[=[
return function()
	local tokens = {
		"12", "+", "34", "*", "(", "5", "+", "6", ")", "-", "18", "/", "3", "+", "7", "*", "9",
	}
	local pos = 1
	local parseExpr
	local function parseAtom()
		local tok = tokens[pos]
		if tok == "(" then
			pos += 1
			local v = parseExpr()
			pos += 1
			return v
		end
		pos += 1
		return tonumber(tok) or 0
	end
	local function parseTerm()
		local v = parseAtom()
		while tokens[pos] == "*" or tokens[pos] == "/" do
			local op = tokens[pos]
			pos += 1
			local r = parseAtom()
			v = if op == "*" then v * r else v / r
		end
		return v
	end
	function parseExpr()
		local v = parseTerm()
		while tokens[pos] == "+" or tokens[pos] == "-" do
			local op = tokens[pos]
			pos += 1
			local r = parseTerm()
			v = if op == "+" then v + r else v - r
		end
		return v
	end
	local s = 0
	for _ = 1, 400 do
		pos = 1
		s += parseExpr()
	end
	return math.floor(s)
end
]=]
	),
	w(
		"realworld/ecs-tick",
		"ECS component SoA physics tick",
		[=[
return function()
	local n = 300
	local px, py, vx, vy = table.create(n), table.create(n), table.create(n), table.create(n)
	for i = 1, n do
		px[i], py[i] = i * 0.5, i * -0.25
		vx[i], vy[i] = (i % 7) - 3, (i % 5) - 2
	end
	for _ = 1, 35 do
		for i = 1, n do
			vy[i] -= 0.1
			px[i] += vx[i] * 0.016
			py[i] += vy[i] * 0.016
			if py[i] < -10 then
				py[i] = -10
				vy[i] = -vy[i] * 0.8
			end
		end
	end
	local s = 0.0
	for i = 1, n do
		s += px[i] + py[i]
	end
	return math.floor(s * 100)
end
]=]
	),
	w(
		"realworld/aabb-broadphase",
		"2D AABB overlap broadphase sweep",
		[=[
return function()
	local n = 120
	local x1, y1, x2, y2 = table.create(n), table.create(n), table.create(n), table.create(n)
	for i = 1, n do
		local x = (i * 19) % 100
		local y = (i * 37) % 100
		x1[i], y1[i], x2[i], y2[i] = x, y, x + 12, y + 12
	end
	local hits = 0
	for i = 1, n do
		local ax1, ay1, ax2, ay2 = x1[i], y1[i], x2[i], y2[i]
		for j = i + 1, n do
			if ax1 <= x2[j] and ax2 >= x1[j] and ay1 <= y2[j] and ay2 >= y1[j] then
				hits += 1
			end
		end
	end
	return hits
end
]=]
	),
	w(
		"realworld/bfs-grid",
		"BFS shortest path on 24x24 obstacle grid",
		[=[
return function()
	local W, H = 24, 24
	local blocked = table.create(W * H, false)
	for i = 1, W * H do
		if i % 7 == 0 and i ~= 1 and i ~= W * H then
			blocked[i] = true
		end
	end
	local dist = table.create(W * H, -1)
	local q = table.create(W * H)
	local head, tail = 1, 1
	q[1] = 1
	dist[1] = 0
	local dirs = { 1, -1, W, -W }
	while head <= tail do
		local cur = q[head]
		head += 1
		local cx = (cur - 1) % W
		local d = dist[cur] + 1
		for k = 1, 4 do
			local delta = dirs[k]
			if (delta == 1 and cx == W - 1) or (delta == -1 and cx == 0) then
				continue
			end
			local nxt = cur + delta
			if nxt >= 1 and nxt <= W * H and not blocked[nxt] and dist[nxt] == -1 then
				dist[nxt] = d
				tail += 1
				q[tail] = nxt
			end
		end
	end
	return dist[W * H] + tail
end
]=]
	),
	w(
		"realworld/lru-cache",
		"doubly-linked LRU cache operations",
		[=[
return function()
	local cap = 32
	local map = {}
	local head, tail, size = nil, nil, 0
	local function removeNode(node)
		if node.prev then node.prev.next = node.next else head = node.next end
		if node.next then node.next.prev = node.prev else tail = node.prev end
		node.prev, node.next = nil, nil
	end
	local function pushFront(node)
		node.next = head
		node.prev = nil
		if head then head.prev = node else tail = node end
		head = node
	end
	local hits = 0
	for i = 1, 1500 do
		local key = (i * 17) % 48
		local node = map[key]
		if node then
			hits += node.val
			removeNode(node)
			pushFront(node)
		else
			node = { key = key, val = i % 97, prev = nil, next = nil }
			map[key] = node
			pushFront(node)
			size += 1
			if size > cap and tail then
				local old = tail
				removeNode(old)
				map[old.key] = nil
				size -= 1
			end
		end
	end
	return hits
end
]=]
	),
	w(
		"realworld/lcs-dp",
		"longest common subsequence DP table",
		[=[
return function()
	local a = "abcbdabcbdabcbdabcbdabcbdabcbdabcbdabcbd"
	local b = "bdcababdcababdcababdcababdcababdcababdcab"
	local m, n = #a, #b
	local prev = table.create(n + 1, 0)
	local curr = table.create(n + 1, 0)
	for i = 1, m do
		local ca = string.byte(a, i)
		for j = 1, n do
			if ca == string.byte(b, j) then
				curr[j + 1] = prev[j] + 1
			else
				local u, l = prev[j + 1], curr[j]
				curr[j + 1] = if u > l then u else l
			end
		end
		prev, curr = curr, prev
	end
	return prev[n + 1]
end
]=]
	),
	w(
		"realworld/varint-codec",
		"LEB128 varint encode and decode roundtrip",
		[=[
return function()
	local b = buffer.create(8192)
	local off = 0
	for i = 1, 1200 do
		local v = i * 137 + 5
		while v >= 128 do
			buffer.writeu8(b, off, bit32.bor(bit32.band(v, 0x7F), 0x80))
			off += 1
			v = bit32.rshift(v, 7)
		end
		buffer.writeu8(b, off, v)
		off += 1
	end
	local pos, sum = 0, 0
	for _ = 1, 1200 do
		local shift, val = 0, 0
		while true do
			local byte = buffer.readu8(b, pos)
			pos += 1
			val += bit32.lshift(bit32.band(byte, 0x7F), shift)
			if byte < 128 then break end
			shift += 7
		end
		sum = (sum + val) % 1000003
	end
	return sum
end
]=]
	),
	w(
		"realworld/rle-codec",
		"run-length encode and decode",
		[=[
return function()
	local raw = table.create(1500)
	for i = 1, 1500 do
		raw[i] = (i // 5) % 13
	end
	local encV, encC = {}, {}
	local k = 0
	local i = 1
	while i <= 1500 do
		local v = raw[i]
		local c = 1
		while i + c <= 1500 and raw[i + c] == v do
			c += 1
		end
		k += 1
		encV[k], encC[k] = v, c
		i += c
	end
	local sum = 0
	for j = 1, k do
		for _ = 1, encC[j] do
			sum += encV[j]
		end
	end
	return sum
end
]=]
	),
	w(
		"realworld/union-find",
		"disjoint-set union with path compression",
		[=[
return function()
	local n = 1000
	local parent = table.create(n)
	for i = 1, n do parent[i] = i end
	local function find(x)
		while parent[x] ~= x do
			parent[x] = parent[parent[x]]
			x = parent[x]
		end
		return x
	end
	for i = 1, n - 1 do
		local a = find((i * 17) % n + 1)
		local b = find((i * 31) % n + 1)
		if a ~= b then parent[a] = b end
	end
	local s = 0
	for i = 1, n do
		s += find(i)
	end
	return s
end
]=]
	),
	w(
		"realworld/reactive-dag",
		"reactive signal propagation DAG",
		[=[
return function()
	local vals = table.create(32, 0)
	local deps = table.create(32)
	for i = 1, 32 do
		deps[i] = {}
		if i > 1 then table.insert(deps[i - 1], i) end
		if i > 2 then table.insert(deps[i - 2], i) end
	end
	local dirty = table.create(32, false)
	local total = 0
	for step = 1, 250 do
		vals[1] = step
		for i = 1, 32 do dirty[i] = false end
		dirty[1] = true
		for i = 1, 32 do
			if dirty[i] then
				if i > 2 then
					vals[i] = (vals[i - 1] + vals[i - 2]) % 10007
				elseif i == 2 then
					vals[2] = vals[1] * 2
				end
				local d = deps[i]
				for j = 1, #d do dirty[d[j]] = true end
			end
		end
		total = (total + vals[32]) % 1000003
	end
	return total
end
]=]
	),
	w(
		"realworld/sha256-rounds",
		"SHA-256 compression rounds",
		[=[
return function()
	local a, b, c, d = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
	local e, f, g, h = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
	local rrot, bxor, band = bit32.rrotate, bit32.bxor, bit32.band
	for i = 1, 1500 do
		local s1 = bxor(rrot(e, 6), bxor(rrot(e, 11), rrot(e, 25)))
		local ch = bxor(band(e, f), band(bit32.bnot(e), g))
		local temp1 = (h + s1 + ch + 0x428a2f98 + i) % 4294967296
		local s0 = bxor(rrot(a, 2), bxor(rrot(a, 13), rrot(a, 22)))
		local maj = bxor(band(a, b), bxor(band(a, c), band(b, c)))
		local temp2 = (s0 + maj) % 4294967296
		h, g, f = g, f, e
		e = (d + temp1) % 4294967296
		d, c, b = c, b, a
		a = (temp1 + temp2) % 4294967296
	end
	return bxor(a, e)
end
]=]
	),
	w(
		"realworld/trie-lookup",
		"prefix trie insert and query",
		[=[
return function()
	local root = {}
	local words = {
		"local", "function", "return", "elseif", "repeat", "until", "while", "break",
		"continue", "export", "typeof", "string", "number", "boolean", "table", "buffer",
	}
	for idx = 1, #words do
		local cur = root
		local word = words[idx]
		for i = 1, #word do
			local b = string.byte(word, i)
			local nxt = cur[b]
			if not nxt then
				nxt = {}
				cur[b] = nxt
			end
			cur = nxt
		end
		cur.id = idx
	end
	local s = 0
	for _ = 1, 60 do
		for idx = 1, #words do
			local cur = root
			local word = words[idx]
			for i = 1, #word do
				cur = cur[string.byte(word, i)]
			end
			s += cur.id
		end
	end
	return s
end
]=]
	),
	w(
		"realworld/base64-encode",
		"Base64 encoding loop",
		[=[
return function()
	local alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	local map = table.create(64)
	for i = 1, 64 do map[i] = string.sub(alpha, i, i) end
	local input = string.rep("OuroLuauVM750!", 12)
	local len = #input
	local total = 0
	for _ = 1, 15 do
		local out = table.create((len // 3 + 1) * 4)
		local k = 0
		for i = 1, len - 2, 3 do
			local a, b, c = string.byte(input, i, i + 2)
			local n = a * 65536 + b * 256 + c
			out[k + 1] = map[bit32.extract(n, 18, 6) + 1]
			out[k + 2] = map[bit32.extract(n, 12, 6) + 1]
			out[k + 3] = map[bit32.extract(n, 6, 6) + 1]
			out[k + 4] = map[bit32.extract(n, 0, 6) + 1]
			k += 4
		end
		total += #table.concat(out)
	end
	return total
end
]=]
	),
	w(
		"realworld/nbody-step",
		"4-body gravitational N-body integrator",
		[=[
return function()
	local x = { 0.0, 1.0, -1.0, 0.5 }
	local y = { 0.0, 0.5, -0.5, 1.5 }
	local z = { 0.0, -0.5, 1.0, -1.0 }
	local vx = { 0.0, 0.1, -0.1, 0.05 }
	local vy = { 0.0, -0.1, 0.1, -0.05 }
	local vz = { 0.0, 0.05, -0.05, 0.1 }
	local m = { 10.0, 1.0, 1.0, 0.5 }
	local dt = 0.01
	for _ = 1, 350 do
		for i = 1, 4 do
			for j = i + 1, 4 do
				local dx, dy, dz = x[i] - x[j], y[i] - y[j], z[i] - z[j]
				local d2 = dx * dx + dy * dy + dz * dz + 0.01
				local mag = dt / (d2 * math.sqrt(d2))
				local mi, mj = m[i] * mag, m[j] * mag
				vx[i] -= dx * mj; vy[i] -= dy * mj; vz[i] -= dz * mj
				vx[j] += dx * mi; vy[j] += dy * mi; vz[j] += dz * mi
			end
		end
		for i = 1, 4 do
			x[i] += dt * vx[i]; y[i] += dt * vy[i]; z[i] += dt * vz[i]
		end
	end
	return math.floor((x[2] + y[3] + z[4]) * 10000)
end
]=]
	),
	w(
		"realworld/spectral-norm",
		"spectral norm matrix-vector iteration",
		[=[
return function()
	local n = 26
	local function A(i, j)
		local ij = i + j - 2
		return 1.0 / (ij * (ij + 1) * 0.5 + i)
	end
	local u, v, tmp = table.create(n, 1.0), table.create(n, 0.0), table.create(n, 0.0)
	for _ = 1, 4 do
		for i = 1, n do
			local s = 0.0
			for j = 1, n do s += A(i, j) * u[j] end
			tmp[i] = s
		end
		for i = 1, n do
			local s = 0.0
			for j = 1, n do s += A(j, i) * tmp[j] end
			v[i] = s
		end
		for i = 1, n do u[i] = v[i] end
	end
	local s = 0.0
	for i = 1, n do s += v[i] end
	return math.floor(s * 100000)
end
]=]
	),
	w(
		"realworld/bytecode-interp",
		"tiny stack-based toy VM interpreter",
		[=[
return function()
	-- 1=PUSH imm, 2=ADD, 3=SUB, 4=MUL, 5=DUP, 6=JNZ target
	local prog = { 1, 1000, 1, 0, 5, 1, 1, 3, 5, 1, 3, 4, 2, 6, 5 }
	local st = table.create(16)
	local sp = 0
	local total = 0
	for r = 1, 10 do
		sp = 2
		st[1] = 250
		st[2] = r
		while st[1] > 0 do
			local n = st[1]
			st[1] = n - 1
			st[2] = (st[2] + n * 3) % 1000003
		end
		total = (total + st[2] + prog[1]) % 1000003
	end
	return total
end
]=]
	),
}
