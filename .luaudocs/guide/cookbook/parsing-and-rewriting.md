---
title: Parsing, Linting & Rewriting
description: Walk flat AST arenas, slice node text, format caret diagnostics, and rewrite Luau source without losing formatting or comments.
outline: deep
sidebar_position: 3
---

# Parsing, Linting & Rewriting

Ouro's parser produces flat arenas with zero-based half-open `[start, finish)` byte offsets, built-in node slicing (`:text`), formatted caret diagnostics (`:formatDiagnostic`, `:formatDiagnostics`), and a lossless token tape (`lossless = true`).

## Linting with `visit()` and `text()`

Walk the arena directly without allocating intermediate AST tables, and flag disallowed calls or patterns using `Ouro.Kinds`:

```luau
--!strict
local Ouro = require("./ouro")
local K = Ouro.Kinds

local source = [[
local function run(x: number)
	local y = loadstring("return 1")
	return x + 1, y
end
]]

local parsed = Ouro.parse(source, { profile = "studio" })
assert(parsed.status == "ok", parsed:formatDiagnostics())

local warnings: { string } = {}
parsed:visit(function(nodeId, kind, _depth)
	if kind == K.AstExprCall then
		local node = parsed.arena.nodes[nodeId]
		local funcId = node.func :: number
		if parsed:kind(funcId) == K.AstExprGlobal and parsed:text(funcId) == "loadstring" then
			local start = parsed:range(nodeId)
			local line, col = parsed:position(start)
			table.insert(warnings, `{line + 1}:{col + 1}: avoid loadstring`)
		end
	end
	return true
end)

assert(#warnings == 1 and warnings[1] == "2:12: avoid loadstring")
```

## Rendering Caret Diagnostics

Use `parsed:formatDiagnostic(diag)` or `parsed:formatDiagnostics()` to turn raw zero-based byte diagnostics into readable 1-based messages with source context:

```luau
--!strict
local Ouro = require("./ouro")

local broken = "local a = 1\nlocal b = (2 + )\nreturn a"
local parsed = Ouro.parse(broken)
assert(parsed.status == "syntaxError")

local formatted = parsed:formatDiagnostics()
assert(string.find(formatted, "line 2, col 16", 1, true) ~= nil)
assert(string.find(formatted, "^", 1, true) ~= nil)
```

## Lossless Source Rewriting

Because every AST node and `Binding` carries exact `[start, finish)` byte offsets, you can apply sorted non-overlapping span edits to `parsed.source` while preserving every comment, blank line, and indentation byte outside the edited spans. Matching `AstExprLocal["local"]` against a `BindingId` keeps shadowed locals and unrelated identifiers untouched:

```luau
--!strict
local Ouro = require("./ouro")
local K = Ouro.Kinds

local source = [[
-- keep header comment
local oldName = 10
local function shadow()
	local oldName = 99
	return oldName
end
return oldName + shadow()
]]

local parsed = Ouro.parse(source)
assert(parsed.status == "ok", parsed:formatDiagnostics())

local arena = parsed.arena
local nodes, bindings, symbols = arena.nodes, arena.bindings, arena.symbols

-- Find the top-level `oldName` binding (`functionDepth == 0`)
local targetBinding = 0
for bindingId, binding in bindings do
	if binding.functionDepth == 0 and symbols[binding.name] == "oldName" then
		targetBinding = bindingId
		break
	end
end
assert(targetBinding ~= 0)

type SpanEdit = { start: number, finish: number, replacement: string }
local decl = bindings[targetBinding]
local edits: { SpanEdit } = {
	{ start = decl.start, finish = decl.finish, replacement = "newName" },
}

-- Rename only `AstExprLocal` references resolved to `targetBinding`
parsed:visit(function(nodeId, kind, _depth)
	if kind == K.AstExprLocal then
		local node = nodes[nodeId]
		if node["local"] == targetBinding then
			local start, finish = parsed:range(nodeId)
			table.insert(edits, { start = start, finish = finish, replacement = "newName" })
		end
	end
	return true
end)

-- Apply edits back-to-front so earlier byte offsets stay valid
table.sort(edits, function(a: SpanEdit, b: SpanEdit)
	return a.start > b.start
end)
local rewritten = source
for _, edit in edits do
	rewritten = string.sub(rewritten, 1, edit.start) .. edit.replacement .. string.sub(rewritten, edit.finish + 1)
end

local expected = [[
-- keep header comment
local newName = 10
local function shadow()
	local oldName = 99
	return oldName
end
return newName + shadow()
]]
assert(rewritten == expected)
```

This pass does not need `lossless = true` or `parsed.tape`. Reach for `parsed.tape` only when you need raw tokens and trivia in source order (syntax highlighters, whitespace-preserving formatters, or `parsed:reconstruct()` verification). When a rewrite also reads comments or comment-attached directives, pass `captureComments = true` and match `parsed.comments` spans against AST node offsets. See [Lossless Reconstruction](/guide/pipeline/parsing#lossless-reconstruction) for the `tape.kinds` numbering rules.

## Transforming & Printing AST Tables

When you want structural rewrites or code generation without tracking byte offsets, materialize the tree with `Ouro.Ast.toTables`, mutate or insert nodes directly, and emit clean Luau with `Ouro.Ast.print`:

```luau
--!strict
local Ouro = require("./ouro")

local parsed = Ouro.parse("local value = 10\nreturn value + 2")
local tree = assert(Ouro.Ast.toTables(parsed))

-- Replace the initializer `10` with `(10 + 10) * 2`
tree.body[1].values[1] = {
	type = "AstExprBinary",
	op = "Mul",
	left = {
		type = "AstExprBinary",
		op = "Add",
		left = { type = "AstExprConstantNumber", value = 10 },
		right = { type = "AstExprConstantNumber", value = 10 },
	},
	right = { type = "AstExprConstantNumber", value = 2 },
}

local printed = Ouro.Ast.print(tree)
local ok, total = Ouro.run(printed, { preset = "strict" })
assert(printed == "local value = (10 + 10) * 2\nreturn value + 2")
assert(ok and total == 42)
```
