--!optimize 2
-- MIT License. Aggregated Ouro benchmark workload registry (9 categories, 186 workloads + 18 perturbation pairs).

local Calls = require("@self/Calls")
local Tables = require("@self/Tables")
local Loops = require("@self/Loops")
local Strings = require("@self/Strings")
local Arithmetic = require("@self/Arithmetic")
local Closures = require("@self/Closures")
local Metatables = require("@self/Metatables")
local Coroutines = require("@self/Coroutines")
local Realworld = require("@self/Realworld")
local Perturbations = require("@self/Perturbations")

local categories = {
	"calls",
	"tables",
	"loops",
	"strings",
	"arithmetic",
	"closures",
	"metatables",
	"coroutines",
	"realworld",
}

local groups = {
	Calls,
	Tables,
	Loops,
	Strings,
	Arithmetic,
	Closures,
	Metatables,
	Coroutines,
	Realworld,
}

local workloads = {}
for _, group in groups do
	for _, item in group do
		table.insert(workloads, item)
	end
end

return {
	categories = categories,
	workloads = workloads,
	perturbations = Perturbations,
}
