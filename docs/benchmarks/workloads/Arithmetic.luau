--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Arithmetic category (22 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "arithmetic", desc = desc, src = src }
end

return {
	w(
		"arithmetic/int-lcg",
		"linear congruential recurrence",
		[[
return function()
	local x = 1337
	local s = 0
	for _ = 1, 18000 do
		x = (x * 1664525 + 1013904223) % 4294967296
		s = (s + x) % 1000000007
	end
	return s
end
]]
	),
	w(
		"arithmetic/horner-poly",
		"degree-6 Horner polynomial evaluation",
		[[
return function()
	local s = 0.0
	for i = 1, 10000 do
		local x = i * 0.0001
		local p = (((((0.5 * x - 1.25) * x + 2.5) * x - 0.75) * x + 1.5) * x - 0.25) * x + 1.0
		s += p
	end
	return math.floor(s * 1000)
end
]]
	),
	w(
		"arithmetic/float-newton-sqrt",
		"Newton-Raphson square root iterations",
		[[
return function()
	local s = 0.0
	for i = 1, 2500 do
		local n = i * 1.5 + 2.0
		local x = n * 0.5
		for _ = 1, 6 do
			x = 0.5 * (x + n / x)
		end
		s += x
	end
	return math.floor(s * 100)
end
]]
	),
	w(
		"arithmetic/idiv-mod",
		"floor division and modulo mix",
		[[
return function()
	local s = 0
	for i = 1, 18000 do
		s += (i * 19) // 7 - (i * 13) % 11
	end
	return s
end
]]
	),
	w(
		"arithmetic/pow-sqrt",
		"power and half-power square root",
		[[
return function()
	local s = 0.0
	for i = 1, 8000 do
		s += (i ^ 0.5) + ((i % 9 + 1) ^ 2)
	end
	return math.floor(s * 100)
end
]]
	),
	w(
		"arithmetic/math-trig",
		"math.sin and math.cos fastcalls",
		[[
return function()
	local s = 0.0
	for i = 1, 6000 do
		local a = i * 0.001
		s += math.sin(a) + math.cos(a)
	end
	return math.floor(s * 10000)
end
]]
	),
	w(
		"arithmetic/math-minmax-clamp",
		"math.min, max, abs, clamp fastcalls",
		[[
return function()
	local s = 0
	for i = 1, 12000 do
		local a = (i * 17) % 100 - 50
		local b = (i * 31) % 100 - 50
		s += math.clamp(math.max(math.abs(a), math.min(a, b)), -20, 40)
	end
	return s
end
]]
	),
	w(
		"arithmetic/math-floor-ceil",
		"math.floor, ceil, round, sqrt",
		[[
return function()
	local s = 0
	for i = 1, 10000 do
		local x = i * 0.37
		s += math.floor(x) + math.ceil(x) - math.round(x)
	end
	return s
end
]]
	),
	w(
		"arithmetic/math-exp-log",
		"math.exp and math.log fastcalls",
		[[
return function()
	local s = 0.0
	for i = 1, 5000 do
		local x = (i % 50) * 0.05 + 0.1
		s += math.log(math.exp(x) + 1.0)
	end
	return math.floor(s * 1000)
end
]]
	),
	w(
		"arithmetic/bit32-xor-shift",
		"bit32 xorshift32 PRNG",
		[[
return function()
	local x = 2463534242
	local s = 0
	for _ = 1, 12000 do
		x = bit32.bxor(x, bit32.lshift(x, 13))
		x = bit32.bxor(x, bit32.rshift(x, 17))
		x = bit32.bxor(x, bit32.lshift(x, 5))
		s = bit32.bxor(s, x)
	end
	return s
end
]]
	),
	w(
		"arithmetic/bit32-rotate",
		"bit32.lrotate and rrotate rounds",
		[[
return function()
	local a, b = 0x12345678, 0x9ABCDEF0
	for i = 1, 10000 do
		a = bit32.bxor(bit32.lrotate(a, 7), b + i)
		b = bit32.bxor(bit32.rrotate(b, 11), a)
	end
	return bit32.bxor(a, b)
end
]]
	),
	w(
		"arithmetic/bit32-extract-replace",
		"bit32.extract and replace bitfields",
		[[
return function()
	local v = 0x5A5A5A5A
	local s = 0
	for i = 1, 10000 do
		local f = bit32.extract(v, (i % 24), 8)
		v = bit32.replace(v, (f + i) % 256, (i % 24), 8)
		s = bit32.bxor(s, v)
	end
	return s
end
]]
	),
	w(
		"arithmetic/bit32-chacha-qr",
		"ChaCha20 quarter-round kernel",
		[[
return function()
	local a, b, c, d = 0x11111111, 0x01020304, 0x9b8d6f43, 0x01234567
	for _ = 1, 4000 do
		a = (a + b) % 4294967296; d = bit32.lrotate(bit32.bxor(d, a), 16)
		c = (c + d) % 4294967296; b = bit32.lrotate(bit32.bxor(b, c), 12)
		a = (a + b) % 4294967296; d = bit32.lrotate(bit32.bxor(d, a), 8)
		c = (c + d) % 4294967296; b = bit32.lrotate(bit32.bxor(b, c), 7)
	end
	return bit32.bxor(bit32.bxor(a, b), bit32.bxor(c, d))
end
]]
	),
	w(
		"arithmetic/bit32-crc32",
		"table-driven CRC32 checksum",
		[[
return function()
	local tbl = table.create(256)
	for i = 0, 255 do
		local c = i
		for _ = 1, 8 do
			if bit32.band(c, 1) ~= 0 then
				c = bit32.bxor(bit32.rshift(c, 1), 0xEDB88320)
			else
				c = bit32.rshift(c, 1)
			end
		end
		tbl[i + 1] = c
	end
	local crc = 0xFFFFFFFF
	for i = 1, 4000 do
		local idx = bit32.band(bit32.bxor(crc, i % 256), 0xFF) + 1
		crc = bit32.bxor(bit32.rshift(crc, 8), tbl[idx])
	end
	return bit32.bxor(crc, 0xFFFFFFFF)
end
]]
	),
	w(
		"arithmetic/vector-dot-cross",
		"vector.create, dot, cross, magnitude",
		[[
return function()
	local a = vector.create(1, 2, 3)
	local b = vector.create(4, -1, 2)
	local s = 0.0
	for i = 1, 6000 do
		local c = vector.cross(a, b)
		s += vector.dot(c, a) + vector.magnitude(b)
		a = vector.create((i % 7) - 3, (i % 5) - 2, 1)
	end
	return math.floor(s * 100)
end
]]
	),
	w(
		"arithmetic/vector-arith",
		"native vector +, -, *, / arithmetic",
		[[
return function()
	local pos = vector.create(0, 0, 0)
	local vel = vector.create(0.25, -0.5, 0.75)
	local acc = vector.create(0.01, -0.02, 0.005)
	for _ = 1, 10000 do
		vel = vel + acc
		pos = pos + vel * 0.5
	end
	return math.floor((pos.x + pos.y + pos.z) * 10)
end
]]
	),
	w(
		"arithmetic/vector-normalize",
		"vector.normalize and vector.lerp",
		[[
return function()
	local a = vector.create(1, 2, 3)
	local b = vector.create(-2, 4, 1)
	local s = 0.0
	for i = 1, 6000 do
		local t = (i % 100) * 0.01
		local v = vector.normalize(vector.lerp(a, b, t))
		s += v.x + v.y + v.z
	end
	return math.floor(s * 1000)
end
]]
	),
	w(
		"arithmetic/ieee-nonassoc",
		"IEEE-754 non-associative 2^53 boundary",
		[[
return function()
	local big = 9007199254740992
	local s = 0
	for i = 1, 10000 do
		local v = (big + 1) - big
		local u = big + (1 - big)
		s += v + u + (i % 3)
	end
	return s
end
]]
	),
	w(
		"arithmetic/gcd-euclid",
		"Euclidean GCD loop",
		[[
return function()
	local s = 0
	for i = 1, 3000 do
		local a, b = i * 97 + 13, i * 41 + 7
		while b ~= 0 do
			a, b = b, a % b
		end
		s += a
	end
	return s
end
]]
	),
	w(
		"arithmetic/complex-mandel",
		"Mandelbrot escape-time grid",
		[[
return function()
	local total = 0
	for py = -16, 16 do
		local ci = py * 0.07
		for px = -24, 12 do
			local cr = px * 0.07
			local zr, zi = 0.0, 0.0
			local iter = 0
			while zr * zr + zi * zi <= 4.0 and iter < 24 do
				zr, zi = zr * zr - zi * zi + cr, 2.0 * zr * zi + ci
				iter += 1
			end
			total += iter
		end
	end
	return total
end
]]
	),
	w(
		"arithmetic/pi-leibniz",
		"alternating Leibniz pi series",
		[[
return function()
	local sum = 0.0
	local sign = 1.0
	for i = 0, 15000 do
		sum += sign / (2 * i + 1)
		sign = -sign
	end
	return math.floor(sum * 4 * 1000000)
end
]]
	),
	w(
		"arithmetic/mat3-vec3",
		"scalar 3x3 matrix-vector transform",
		[[
return function()
	local x, y, z = 1.0, 2.0, 3.0
	local m11, m12, m13 = 0.98, -0.15, 0.12
	local m21, m22, m23 = 0.14, 0.97, -0.18
	local m31, m32, m33 = -0.11, 0.19, 0.97
	for _ = 1, 8000 do
		local nx = m11 * x + m12 * y + m13 * z
		local ny = m21 * x + m22 * y + m23 * z
		local nz = m31 * x + m32 * y + m33 * z
		local inv = 1.0 / math.sqrt(nx * nx + ny * ny + nz * nz)
		x, y, z = nx * inv, ny * inv, nz * inv
	end
	return math.floor((x + y + z) * 100000)
end
]]
	),
}
