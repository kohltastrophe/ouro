--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Metatables category (20 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "metatables", desc = desc, src = src }
end

return {
	w(
		"metatables/index-table",
		"__index table prototype lookup",
		[=[
return function()
	local proto = { a = 3, b = 7, c = 11 }
	local mt = { __index = proto }
	local obj = setmetatable({ x = 1 }, mt)
	local s = 0
	for i = 1, 8000 do
		s += obj.a + obj.b + obj.c + obj.x + (i % 5)
	end
	return s
end
]=]
	),
	w(
		"metatables/index-chain3",
		"3-level __index prototype chain",
		[=[
return function()
	local p3 = { base = 17 }
	local p2 = setmetatable({ mid = 5 }, { __index = p3 })
	local p1 = setmetatable({ top = 2 }, { __index = p2 })
	local obj = setmetatable({}, { __index = p1 })
	local s = 0
	for _ = 1, 5000 do
		s += obj.top + obj.mid + obj.base
	end
	return s
end
]=]
	),
	w(
		"metatables/index-fn",
		"__index function dynamic lookup",
		[=[
return function()
	local obj = setmetatable({}, {
		__index = function(_, k)
			return k * 3 + 1
		end,
	})
	local s = 0
	for i = 1, 5000 do
		s += obj[i % 100]
	end
	return s
end
]=]
	),
	w(
		"metatables/newindex-fn",
		"__newindex function interceptor",
		[=[
return function()
	local store = {}
	local proxy = setmetatable({}, {
		__newindex = function(_, k, v)
			store[k] = v * 2
		end,
	})
	for i = 1, 4000 do
		proxy[i % 64] = i
	end
	local s = 0
	for i = 0, 63 do
		s += store[i] or 0
	end
	return s
end
]=]
	),
	w(
		"metatables/newindex-table",
		"__newindex forwarding table",
		[=[
return function()
	local backing = {}
	local proxy = setmetatable({}, { __newindex = backing })
	for i = 1, 6000 do
		proxy[i % 128] = i * 3
	end
	local s = 0
	for i = 0, 127 do
		s += backing[i] or 0
	end
	return s
end
]=]
	),
	w(
		"metatables/oop-methods",
		"OOP class method dispatch via __index",
		[=[
return function()
	local Vec = {}
	Vec.__index = Vec
	function Vec.new(x, y)
		return setmetatable({ x = x, y = y }, Vec)
	end
	function Vec:add(dx, dy)
		self.x += dx
		self.y += dy
		return self.x + self.y
	end
	local v = Vec.new(0, 0)
	local s = 0
	for i = 1, 6000 do
		s = (s + v:add(i % 7, i % 5)) % 1000003
	end
	return s
end
]=]
	),
	w(
		"metatables/oop-alloc-methods",
		"allocating OOP objects and calling methods",
		[=[
return function()
	local Box = {}
	Box.__index = Box
	function Box.new(w, h)
		return setmetatable({ w = w, h = h }, Box)
	end
	function Box:area()
		return self.w * self.h
	end
	local s = 0
	for i = 1, 2500 do
		local b = Box.new(i % 20 + 1, i % 15 + 1)
		s += b:area()
	end
	return s
end
]=]
	),
	w(
		"metatables/add-operator",
		"__add metamethod operator overload",
		[=[
return function()
	local mt
	mt = {
		__add = function(a, b)
			return setmetatable({ v = (a.v + b.v) % 1000003 }, mt)
		end,
	}
	local acc = setmetatable({ v = 0 }, mt)
	local inc = setmetatable({ v = 7 }, mt)
	for _ = 1, 2500 do
		acc = acc + inc
	end
	return acc.v
end
]=]
	),
	w(
		"metatables/arith-vec2",
		"Vec2 __add, __sub, __mul operators",
		[=[
return function()
	local mt
	mt = {
		__add = function(a, b) return setmetatable({ x = a.x + b.x, y = a.y + b.y }, mt) end,
		__sub = function(a, b) return setmetatable({ x = a.x - b.x, y = a.y - b.y }, mt) end,
		__mul = function(a, k) return setmetatable({ x = a.x * k, y = a.y * k }, mt) end,
	}
	local p = setmetatable({ x = 1, y = 2 }, mt)
	local step = setmetatable({ x = 3, y = 1 }, mt)
	for _ = 1, 1000 do
		p = (p + step * 2) - step
	end
	return p.x + p.y
end
]=]
	),
	w(
		"metatables/call-functor",
		"__call callable table functor",
		[=[
return function()
	local mt = {
		__call = function(self, x)
			self.acc = (self.acc + x * self.scale) % 1000003
			return self.acc
		end,
	}
	local fn = setmetatable({ acc = 1, scale = 5 }, mt)
	local s = 0
	for i = 1, 5000 do
		s = fn(i)
	end
	return s
end
]=]
	),
	w(
		"metatables/eq-lt-compare",
		"__eq and __lt comparison metamethods",
		[=[
return function()
	local mt = {
		__eq = function(a, b) return a.v == b.v end,
		__lt = function(a, b) return a.v < b.v end,
		__le = function(a, b) return a.v <= b.v end,
	}
	local objs = table.create(64)
	for i = 1, 64 do
		objs[i] = setmetatable({ v = (i * 19) % 32 }, mt)
	end
	local s = 0
	for r = 1, 80 do
		for i = 1, 63 do
			if objs[i] < objs[i + 1] then
				s += 1
			elseif objs[i] == objs[i + 1] then
				s += 2
			elseif objs[i] <= objs[i + 1] then
				s += 3
			end
		end
	end
	return s
end
]=]
	),
	w(
		"metatables/len-operator",
		"__len metamethod queries",
		[=[
return function()
	local mt = {
		__len = function(self)
			return self.count
		end,
	}
	local obj = setmetatable({ count = 42 }, mt)
	local s = 0
	for i = 1, 6000 do
		obj.count = i % 100
		s += #obj
	end
	return s
end
]=]
	),
	w(
		"metatables/concat-operator",
		"__concat metamethod",
		[=[
return function()
	local mt = {
		__concat = function(a, b)
			local av = if type(a) == "table" then a.s else a
			local bv = if type(b) == "table" then b.s else b
			return av .. ":" .. bv
		end,
	}
	local tag = setmetatable({ s = "node" }, mt)
	local s = 0
	for i = 1, 2500 do
		local out = tag .. tostring(i % 100)
		s += #out
	end
	return s
end
]=]
	),
	w(
		"metatables/tostring-meta",
		"__tostring formatting calls",
		[=[
return function()
	local mt = {
		__tostring = function(self)
			return "id=" .. tostring(self.id)
		end,
	}
	local obj = setmetatable({ id = 0 }, mt)
	local s = 0
	for i = 1, 2500 do
		obj.id = i
		s += #tostring(obj)
	end
	return s
end
]=]
	),
	w(
		"metatables/unm-operator",
		"__unm unary negation metamethod",
		[=[
return function()
	local mt
	mt = {
		__unm = function(a)
			return setmetatable({ v = -a.v }, mt)
		end,
	}
	local x = setmetatable({ v = 13 }, mt)
	local s = 0
	for _ = 1, 2500 do
		x = -x
		s += x.v
	end
	return s
end
]=]
	),
	w(
		"metatables/proxy-rw",
		"read-write proxy table",
		[=[
return function()
	local real = { a = 1, b = 2, c = 3 }
	local proxy = setmetatable({}, {
		__index = function(_, k) return real[k] end,
		__newindex = function(_, k, v) real[k] = v end,
	})
	for i = 1, 2500 do
		proxy.a = (proxy.a + proxy.b + i) % 10007
		proxy.b = (proxy.b + proxy.c) % 10007
	end
	return proxy.a + proxy.b + proxy.c
end
]=]
	),
	w(
		"metatables/get-set-meta",
		"setmetatable and getmetatable churn",
		[=[
return function()
	local mt1 = { tag = 1 }
	local mt2 = { tag = 2 }
	local s = 0
	for i = 1, 3500 do
		local t = setmetatable({ v = i }, if i % 2 == 0 then mt1 else mt2)
		s += getmetatable(t).tag
	end
	return s
end
]=]
	),
	w(
		"metatables/callable-iter",
		"callable table used in generic for",
		[=[
return function()
	local mt = {
		__call = function(self, _, cur)
			local nxt = cur + 1
			if nxt <= self.limit then
				return nxt, nxt * 2
			end
			return nil
		end,
	}
	local it = setmetatable({ limit = 600 }, mt)
	local s = 0
	for _ = 1, 8 do
		for k, v in it, nil, 0 do
			s = (s + k + v) % 1000003
		end
	end
	return s
end
]=]
	),
	w(
		"metatables/weak-cache",
		"weak-value cache lookups",
		[=[
return function()
	local cache = setmetatable({}, { __mode = "v" })
	local keep = {}
	for i = 1, 200 do
		local box = { v = i * 3 }
		keep[i] = box
		cache[i] = box
	end
	local s = 0
	for r = 1, 25 do
		for i = 1, 200 do
			local b = cache[i]
			if b then
				s += b.v + r
			end
		end
	end
	return s + #keep
end
]=]
	),
	w(
		"metatables/div-mod-idiv",
		"__div, __idiv, and __mod metamethods",
		[=[
return function()
	local mt = {
		__div = function(a, b) return a.v / b.v end,
		__idiv = function(a, b) return a.v // b.v end,
		__mod = function(a, b) return a.v % b.v end,
	}
	local a = setmetatable({ v = 100 }, mt)
	local b = setmetatable({ v = 7 }, mt)
	local s = 0
	for i = 1, 2500 do
		a.v = i * 13 + 5
		s += (a // b) + (a % b) + math.floor(a / b)
	end
	return s
end
]=]
	),
}
