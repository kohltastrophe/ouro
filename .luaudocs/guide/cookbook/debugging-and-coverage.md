---
title: Debugging, Tracing & Coverage
description: Trace calls and lines, intercept global reads and writes, inspect upvalues, and collect per-line execution coverage.
outline: deep
sidebar_position: 4
---

# Debugging, Tracing & Coverage

Ouro's VM supports line stepping, call/return tracing, global read/write auditing, upvalue inspection, stack traces, and statement-level coverage without modifying guest code. `onCall`, `onReturn`, and `coverageLevel` `1`/`2` run on Tier-2 threaded execution. Enabling `onLine` or `onBreak` switches that module lazily to the Tier-3 bytecode dispatcher so line and breakpoint hooks add zero overhead when disabled.

## Tracing Calls, Lines & Global Access

```luau
--!strict
local Ouro = require("./ouro")

local events: { string } = {}
local globalLog: { string } = {}

local sb = Ouro.sandbox({
	preset = "balanced",
	onCall = function(info)
		table.insert(events, `call:{info.name or "<main>"}@{info.depth}`)
	end,
	onReturn = function(info)
		table.insert(events, `ret:{info.name or "<main>"}@{info.depth}`)
	end,
	onLine = function(line, _info)
		table.insert(events, `line:{line}`)
	end,
	getGlobal = function(name, env)
		table.insert(globalLog, `read:{name}`)
		return env[name]
	end,
	setGlobal = function(name, value, env)
		table.insert(globalLog, `write:{name}`)
		env[name] = value
	end,
	safeEnv = true,
})

local ok, result = sb:run([[
local function double(n)
	return n * 2
end
lastResult = double(21)
return lastResult
]])

assert(ok and result == 42)
assert(#events >= 4)
assert(table.find(globalLog, "write:lastResult") ~= nil)
```

## Collecting Line Coverage (`coverageLevel`)

Compile with `coverageLevel = 1` (statements) or `2` (statements and expressions), run the closure, and query [`Ouro.VM.getCoverage`](/api/VM#getcoverage):

```luau
--!strict
local Ouro = require("./ouro")

local source = [[
local function classify(n)
	if n > 0 then
		return "positive"
	else
		return "non-positive"
	end
end
return classify(5)
]]

local fn = assert(Ouro.load(source, {
	compile = { coverageLevel = 1 },
}))
assert(fn() == "positive")

local entries = Ouro.VM.getCoverage(fn)
assert(entries ~= nil)

local foundClassify = false
for _, entry in entries do
	if entry.name == "classify" then
		foundClassify = true
		-- Line 3 (`return "positive"`) ran once; line 5 (`return "non-positive"`) ran zero times
		assert(entry.hits[3] == 1 and entry.hits[5] == 0)
	end
end
assert(foundClassify)
```

## Inspecting Upvalues & Guest Stack Traces

Use [`Ouro.VM.getUpvalues`](/api/VM#getupvalues), [`Ouro.VM.setUpvalue`](/api/VM#setupvalue), and [`Ouro.VM.traceback`](/api/VM#traceback) to inspect live guest closures and format traces from host callbacks:

```luau
--!strict
local Ouro = require("./ouro")

local capturedTrace = ""
local makeCounter = assert(Ouro.load([[
	local count = 10
	return function(step)
		if step == 0 then
			capture()
		end
		count += step
		return count
	end
]], {
	env = Ouro.VM.createEnvironment({
		globals = {
			capture = function()
				capturedTrace = Ouro.VM.traceback("snapshot", 1)
			end,
		},
	}),
	compile = { debugLevel = 2 }, -- preserves local and upvalue names
}))

local counter = makeCounter()
assert(counter(0) == 10)
assert(string.find(capturedTrace, "snapshot", 1, true) ~= nil)

local upvals = Ouro.VM.getUpvalues(counter)
assert(upvals ~= nil and upvals[1].name == "count" and upvals[1].value == 10)
assert(Ouro.VM.setUpvalue(counter, 1, 40))
assert(counter(2) == 42)
```
