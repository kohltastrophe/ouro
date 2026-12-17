--!optimize 2
-- MIT License. Original Ouro benchmark workloads: Strings & Buffers category (20 workloads).

export type WorkloadDef = {
	id: string,
	category: string,
	desc: string,
	src: string,
}

local function w(id: string, desc: string, src: string): WorkloadDef
	return { id = id, category = "strings", desc = desc, src = src }
end

return {
	w(
		"strings/concat-2",
		"two-part string concatenation",
		[[
return function()
	local s = 0
	for i = 1, 5000 do
		local str = "item_" .. tostring(i % 256)
		s += #str
	end
	return s
end
]]
	),
	w(
		"strings/concat-5",
		"five-part string concatenation",
		[[
return function()
	local s = 0
	for i = 1, 3000 do
		local str = "a:" .. tostring(i) .. "/b:" .. tostring(i % 17) .. "!"
		s += #str
	end
	return s
end
]]
	),
	w(
		"strings/table-concat",
		"table.concat builder",
		[[
return function()
	local parts = table.create(128)
	local total = 0
	for r = 1, 60 do
		for i = 1, 128 do
			parts[i] = tostring((i + r) % 97)
		end
		total += #table.concat(parts, ",")
	end
	return total
end
]]
	),
	w(
		"strings/format-mixed",
		"string.format integer and text",
		[[
return function()
	local s = 0
	for i = 1, 2500 do
		local out = string.format("%s:%04d=%x", "node", i, i * 13)
		s += #out + string.byte(out, 6)
	end
	return s
end
]]
	),
	w(
		"strings/sub-slice",
		"string.sub sliding window",
		[[
return function()
	local text = string.rep("abcdefghij0123456789", 40)
	local s = 0
	for i = 1, 4000 do
		local pos = (i % 700) + 1
		local slice = string.sub(text, pos, pos + 15)
		s += string.byte(slice, 1) + string.byte(slice, 16)
	end
	return s
end
]]
	),
	w(
		"strings/byte-scan",
		"string.byte checksum scan",
		[[
return function()
	local text = string.rep("The quick brown fox jumps over the lazy dog. ", 20)
	local len = #text
	local hash = 2166136261
	for _ = 1, 6 do
		for i = 1, len do
			hash = bit32.bxor(hash, string.byte(text, i))
			hash = (hash * 16777619) % 4294967296
		end
	end
	return hash
end
]]
	),
	w(
		"strings/char-build",
		"string.char ASCII construction",
		[[
return function()
	local s = 0
	for i = 1, 4000 do
		local c = string.char(65 + (i % 26), 97 + ((i * 3) % 26), 48 + (i % 10))
		s += string.byte(c, 2)
	end
	return s
end
]]
	),
	w(
		"strings/find-plain",
		"string.find plain substring scan",
		[[
return function()
	local text = string.rep("alpha,beta,gamma,delta,epsilon,", 40)
	local count = 0
	for _ = 1, 25 do
		local pos = 1
		while true do
			local a, b = string.find(text, "gamma", pos, true)
			if not a then break end
			count += a
			pos = b + 1
		end
	end
	return count
end
]]
	),
	w(
		"strings/find-pattern",
		"string.find pattern search",
		[[
return function()
	local text = string.rep("id=4201;name=ouro;ver=750;ok=1;", 30)
	local total = 0
	for _ = 1, 15 do
		local pos = 1
		while true do
			local a, b, num = string.find(text, "=(%d+);", pos)
			if not a then break end
			total += tonumber(num) or 0
			pos = b + 1
		end
	end
	return total
end
]]
	),
	w(
		"strings/gmatch-tokens",
		"string.gmatch identifier tokenization",
		[[
return function()
	local src = string.rep("local sum = alpha + beta * 42 -- comment\n", 40)
	local count = 0
	for _ = 1, 10 do
		for tok in string.gmatch(src, "[%a_][%w_]*") do
			count += #tok
		end
	end
	return count
end
]]
	),
	w(
		"strings/gsub-replace",
		"string.gsub string replacement",
		[[
return function()
	local src = string.rep("foo_bar baz_qux foo_bar ", 30)
	local total = 0
	for _ = 1, 30 do
		local out, n = string.gsub(src, "foo_(%w+)", "%1_foo")
		total += #out + n
	end
	return total
end
]]
	),
	w(
		"strings/split-join",
		"string.split and table.concat roundtrip",
		[[
return function()
	local csv = string.rep("10,20,30,40,50,60,70,80,", 20)
	local total = 0
	for _ = 1, 40 do
		local parts = string.split(csv, ",")
		total += #parts + #table.concat(parts, ";")
	end
	return total
end
]]
	),
	w(
		"strings/upper-lower",
		"string.upper and string.lower",
		[[
return function()
	local base = "OuroLuauCompilerAndVirtualMachine0750"
	local s = 0
	for i = 1, 2000 do
		local u = string.upper(base)
		local l = string.lower(u)
		s += string.byte(u, (i % #u) + 1) + string.byte(l, 1)
	end
	return s
end
]]
	),
	w(
		"strings/pack-unpack",
		"string.pack and string.unpack binary records",
		[[
return function()
	local s = 0
	for i = 1, 1500 do
		local blob = string.pack("<I4i2B", i * 17, -(i % 100), i % 255)
		local a, b, c = string.unpack("<I4i2B", blob)
		s += a + b + c
	end
	return s
end
]]
	),
	w(
		"strings/interp-backtick",
		"interpolated string literals",
		[[
return function()
	local s = 0
	for i = 1, 2500 do
		local tag = `k{i}={i * 2}`
		s += #tag
	end
	return s
end
]]
	),
	w(
		"strings/buffer-u8-rw",
		"buffer readu8 and writeu8 loop",
		[[
return function()
	local b = buffer.create(4096)
	for i = 0, 4095 do
		buffer.writeu8(b, i, (i * 7 + 13) % 256)
	end
	local s = 0
	for i = 0, 4095 do
		s += buffer.readu8(b, i)
	end
	return s
end
]]
	),
	w(
		"strings/buffer-u32-rw",
		"buffer readu32 and writeu32 loop",
		[[
return function()
	local b = buffer.create(4096)
	for i = 0, 1023 do
		buffer.writeu32(b, i * 4, i * 2654435761 % 4294967296)
	end
	local s = 0
	for i = 0, 1023 do
		s = (s + buffer.readu32(b, i * 4)) % 1000000007
	end
	return s
end
]]
	),
	w(
		"strings/buffer-f64-rw",
		"buffer readf64 and writef64 loop",
		[[
return function()
	local b = buffer.create(4096)
	for i = 0, 511 do
		buffer.writef64(b, i * 8, i * 1.25 + 0.5)
	end
	local s = 0
	for i = 0, 511 do
		s += buffer.readf64(b, i * 8)
	end
	return math.floor(s)
end
]]
	),
	w(
		"strings/buffer-bits",
		"buffer readbits and writebits packing",
		[[
return function()
	local b = buffer.create(1024)
	for i = 0, 511 do
		buffer.writebits(b, i * 11, 11, (i * 37) % 2048)
	end
	local s = 0
	for i = 0, 511 do
		s += buffer.readbits(b, i * 11, 11)
	end
	return s
end
]]
	),
	w(
		"strings/buffer-copy-fill",
		"buffer fill, copy, and readstring",
		[[
return function()
	local a = buffer.create(2048)
	local b = buffer.create(2048)
	local s = 0
	for r = 1, 120 do
		buffer.fill(a, 0, (r * 13) % 256, 2048)
		buffer.copy(b, 0, a, 0, 2048)
		s += buffer.readu8(b, (r * 7) % 2048)
	end
	return s
end
]]
	),
}
