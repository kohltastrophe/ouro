--!strict
-- Direct unit tests for the RuntimeEnv hub (environment creation, sandboxing, hidden keys, validation, and wrappers).

local RuntimeEnv = require("../src/VM/RuntimeEnv")
local sert = require("@sert") :: any

local describe = sert.describe
local test = sert.test
local expect = sert

describe("RuntimeEnv", function()
	test("creates isolated and read-only environments with tracked-env lookup", function()
		local env = RuntimeEnv.createEnvironment({ custom = 42 }, { libraries = { "base", "math" } })
		sert.eq(env.custom, 42)
		sert.eq(type(env.math), "table")
		sert.eq(env.string, nil)
		sert.eq(RuntimeEnv.isTrackedEnv(env), false)

		local ro = RuntimeEnv.createEnvironment({ k = 7 }, { libraries = { "base" }, readOnly = true })
		sert.eq(table.isfrozen(ro), true)
		sert.eq(ro.k, 7)

		local forked = RuntimeEnv.sandbox(ro, { extra = 99 })
		sert.eq(forked.k, 7)
		sert.eq(forked.extra, 99)
		forked.mutated = 1
		sert.eq(ro.mutated, nil)
	end)

	test("hides and unhides inherited keys cleanly across sandbox overlays", function()
		local base = RuntimeEnv.createEnvironment(
			{ shared = "visible" },
			{ libraries = { "base", "math" }, readOnly = true }
		)
		local child = RuntimeEnv.sandbox(base)
		sert.eq(child.shared, "visible")
		RuntimeEnv.hideEnvKey(child, "shared")
		sert.eq(child.shared, nil)
		RuntimeEnv.unhideEnvKey(child, "shared")
		sert.eq(child.shared, "visible")

		local roClone = RuntimeEnv.cloneReadOnlyEnv(base, { added = 1 }, { shared = true })
		sert.eq(roClone.added, 1)
		sert.eq(roClone.shared, nil)
	end)

	test("validates compile/load options with close-match suggestions and tracks internal metatables", function()
		local okComp, errComp = pcall(RuntimeEnv.validateCompileOptions, { optimizatonLevel = 2 }, 0)
		sert.eq(okComp, false)
		expect(string.find(tostring(errComp), "did you mean 'optimizationLevel'?", 1, true) ~= nil, tostring(errComp))

		local okLoad, errLoad = pcall(RuntimeEnv.validateLoadOptions, { callLmit = 10 }, 0)
		sert.eq(okLoad, false)
		expect(string.find(tostring(errLoad), "did you mean 'callLimit'?", 1, true) ~= nil, tostring(errLoad))

		local locked = {}
		local realMt = {
			__metatable = "locked",
			__add = function()
				return 1
			end,
		}
		setmetatable(locked, realMt)
		RuntimeEnv.recordLockedMetatable(locked, realMt)
		sert.eq(RuntimeEnv.getInternalMetatable(locked), realMt)
		RuntimeEnv.recordLockedMetatable(locked, nil)
	end)
end)

if not sert._bundled then
	return sert.run(sert.parseCliArgs(...))
end
return nil
