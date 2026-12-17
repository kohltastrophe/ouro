--!strict
local Arena = require("../src/Internal/Arena")
local Grammar = require("../src/Internal/Grammar")
local Ouro = require("../")
local Types = require("../src/Types")
local sert = require("@sert") :: any

local describe = sert.describe
local test = sert.test
local expect = sert

describe("Package", function()
	test("exports root parse, kinds, Ast adapter, and upstream revision", function()
		local result: Ouro.ParseResult = Ouro.parse("local x=1;return x")
		sert.eq(result.status, "ok")
		sert.eq(result:kind(result.root), Ouro.Kinds.AstStatBlock)
		local rootTable: Ouro.AstTable = assert(Ouro.Ast.toTables(result))
		sert.eq(rootTable.type, "AstStatBlock")
		sert.eq(Ouro.upstreamRevision, Grammar.revision)
		sert.eq(Ouro.luauVersion, Grammar.version)
		sert.eq((Ouro.Profiles :: any).upstreamRevision, nil)
		sert.eq((Ouro.Profiles :: any).luauVersion, nil)
		sert.eq(Ouro.Tokens.Eof, 0)
		sert.eq(Ouro.Tokens.Name > 255, true)
		sert.eq(Ouro.Tokens.Comment > 255, true)
		expect(string.match(Ouro.version, "^%d+%.%d+%.%d+") ~= nil, Ouro.version)
		sert.eq(table.isfrozen(getmetatable(Ouro :: any)), true)

		-- Internal loader keys must not leak on the public package metatable
		local rawPkg: any = Ouro
		sert.eq(rawPkg.Parser, nil)
		sert.eq(rawPkg.BytecodeBuilder, nil)
		sert.eq(rawPkg.BytecodeDefs, nil)
		sert.eq(rawPkg.BytecodeCodec, nil)
		sert.eq(rawPkg.DocumentAdapter, nil)

		-- Bytecode error helpers and instruction unpackers live on Ouro.Bytecode, not VM
		local errPayload = Ouro.Bytecode.encodeError(":1: boom")
		sert.eq(Ouro.Bytecode.decodeError(errPayload), ":1: boom")
		sert.eq(Ouro.Bytecode.decodeError(buffer.fromstring(errPayload)), ":1: boom")
		local bc, bcErr = Ouro.compile("local x = 20 + 22; return x")
		sert.eq(bcErr, nil)
		local bcBytes = assert(bc)
		expect(#bcBytes > 0 and string.byte(bcBytes, 1) ~= 0, "compiled bytecode")
		sert.eq(Ouro.Bytecode.decodeError(bcBytes), nil)
		sert.eq(Ouro.Bytecode.decodeError(""), nil)
		sert.eq(type(Ouro.Bytecode.disassemble), "function")
		local pkgDump = assert(Ouro.Bytecode.disassemble(bcBytes))
		expect(string.find(pkgDump, "RETURN", 1, true) ~= nil, pkgDump)
		local badDump, badDumpErr = Ouro.Bytecode.disassemble("not_valid_bytecode")
		sert.eq(badDump, nil)
		expect(type(badDumpErr) == "string" and #(badDumpErr :: string) > 0, tostring(badDumpErr))
		sert.eq(Ouro.Bytecode.insnOp(0x01020304), 4)
		sert.eq(Ouro.Bytecode.insnA(0x01020304), 3)
		sert.eq(Ouro.Bytecode.insnB(0x01020304), 2)
		sert.eq(Ouro.Bytecode.insnC(0x01020304), 1)
		sert.eq(Ouro.Bytecode.insnD(0xFFFF0000), -1)
		sert.eq(Ouro.Bytecode.insnE(0xFFFFFF00), -1)

		local rawVM: any = Ouro.VM
		sert.eq(rawVM.deserialize, nil)
		sert.eq(rawVM.insnOp, nil)
		sert.eq(rawVM.decomposeImportId, nil)
		sert.eq(type(Ouro.run), "function")
		sert.eq(type(Ouro.sandbox), "function")
		sert.eq(type(Ouro.PRESETS), "table")
		sert.eq(table.isfrozen(Ouro.PRESETS), true)
		sert.eq(rawVM.run, nil)
		sert.eq(rawVM.sandbox, nil)
		sert.eq(rawVM.eval, nil)
		sert.eq(rawVM.load, nil)
		sert.eq(rawVM.PRESETS, nil)
		sert.eq(rawVM.DEFAULT_RESOURCE_LIMITS, nil)
		sert.eq(rawVM.classifyError, nil)
		sert.eq(type(Ouro.classifyError), "function")
		sert.eq(type(Ouro.VM.forkEnvironment), "function")
		sert.eq(type(Ouro.VM.getCoverage), "function")
		sert.eq(type(Ouro.VM.cloneFunction), "function")
		sert.eq(type(Ouro.VM.getUpvalues), "function")
		sert.eq(type(Ouro.VM.setUpvalue), "function")
		sert.eq(type(Ouro.VM.resetBudget), "function")

		local envOpts: Ouro.EnvironmentOptions = {
			inheritHost = false,
			libraries = { "base", "math" },
			readOnly = false,
		}
		local loadMode: Ouro.LoadMode = "binary"
		local loadOpts: Ouro.LoadOptions = {
			mode = loadMode,
			safeEnv = true,
			timeout = 5,
			getGlobal = function(name: string, env: { [any]: any })
				return env[name]
			end,
			setGlobal = function(name: string, value: any, env: { [any]: any })
				env[name] = value
			end,
			onCall = function(_info: Ouro.DebugFrameInfo) end,
			onReturn = function(_info: Ouro.DebugFrameInfo) end,
			onLine = function(_line: number, _info: Ouro.DebugFrameInfo) end,
			onBreak = function(_line: number, _info: Ouro.DebugFrameInfo) end,
		}
		local _covCheck: Ouro.CoverageEntry = {
			name = "fn",
			lineDefined = 1,
			hits = { [1] = 1 },
			totalHits = 1,
		}
		local _uvCheck: Ouro.UpvalueInfo = {
			index = 1,
			name = "x",
			value = 42,
		}
		expect(envOpts.inheritHost == false and loadOpts.safeEnv == true, "new root types compile strictly")
		local okCall = pcall(function()
			return rawVM("return 1")
		end)
		sert.eq(okCall, false)

		local fn = assert(Ouro.load(bcBytes, { name = "=pkg", mode = "binary" }))
		sert.eq(fn(), 42)
		sert.eq(Ouro.VM.resetBudget(fn), true)
		local srcFn = assert(Ouro.load("return ... + 1", { name = "=src" }))
		sert.eq(srcFn(41), 42)
	end)

	test("supports context and fragment entrypoints", function()
		local context: Ouro.ParserContext = Ouro.newContext()
		sert.eq(context:parse("return 1").status, "ok")
		sert.eq(context:parseExpression("1 2").status, "ok")
		sert.eq(Ouro.parseExpression("1 2", { requireEOF = true }).status, "syntaxError")
	end)

	test("captures hotcomments, optional comments, and lossless tape independently", function()
		local normal = Ouro.parse("-- hi\n--!strict\nreturn 1")
		sert.eq(#normal.comments, 0)
		sert.eq(normal.hotcomments[1].content, "strict")

		local captured = Ouro.parse("-- hi\nreturn 1", { captureComments = true })
		sert.eq(#captured.comments, 1)

		local lossless = Ouro.parse("-- hi\nreturn 1", { lossless = true, captureComments = false })
		sert.eq(#lossless.comments, 0)
		sert.eq(lossless:reconstruct(), "-- hi\nreturn 1")
	end)

	test("validates AST arena API and custom GrammarFlags tables", function()
		local arena: Arena.ArenaImpl = Arena.new({ "x" })
		local nodeId: Types.NodeId = arena:add({ kind = Arena.Kinds.AstExprConstantNil, start = 0, finish = 3 })
		sert.eq(arena:kind(nodeId), Arena.Kinds.AstExprConstantNil)
		sert.eq(arena:kind(0), 0)
		sert.eq(arena:kindName(nodeId), "AstExprConstantNil")
		sert.eq(arena:kindName(0), "")
		local listId: Types.ListId = arena:list({ nodeId })
		sert.eq(arena:listCount(listId), 1)
		sert.eq(arena:listAt(listId, 1), nodeId)
		sert.eq(arena:listAt(0, 1), nil)
		sert.eq(arena:listAt(listId, 9), nil)
		sert.eq(arena:listItems(listId)[1], nodeId)
		sert.eq(#arena:listItems(0), 0)
		sert.eq(arena:list({}), 0)

		local curried = Ouro.parse("type F = () -> (a: number, string) -> boolean")
		sert.eq(curried.status, "ok")
		local aliasId = curried.arena:listAt(curried.arena.nodes[curried.root].body, 1)
		local fnTypeId = curried.arena.nodes[aliasId].type
		sert.eq(curried:childCount(fnTypeId), 1)
		local retPackId = curried:childAt(fnTypeId, 1)
		local retFnId = curried:childAt(retPackId, 1)
		sert.eq(curried:childCount(retFnId), 4)
		sert.eq(curried:kindName(curried:childAt(retFnId, 3)), "AstArgumentName")

		local confusable = Ouro.parse("local x = \226\128\156")
		sert.eq(confusable.status, "syntaxError")
		expect(
			string.find(confusable.diagnostics[1].message, "U+201c", 1, true) ~= nil,
			confusable.diagnostics[1].message
		)
		local mismatch = Ouro.parse("function f()\n\tif true then\nend\n")
		sert.eq(mismatch.status, "syntaxError")
		expect(
			string.find(mismatch.diagnostics[1].message, "to close 'then'", 1, true) ~= nil,
			mismatch.diagnostics[1].message
		)

		local flags: Ouro.GrammarFlags = { LuauExperimentalIfLocalSyntax = true }
		local condition = Ouro.parse("if local x:number=1 then end", { profile = flags })
		sert.eq(condition.status, "ok")
		local out = assert(Ouro.Ast.toTables(condition))
		sert.eq(out.body[1].conditionLocal.name, "x")
		local conditional = condition.arena.nodes[condition.arena:listAt(condition.arena.nodes[condition.root].body, 1)]
		expect(condition.arena.bindings[conditional.conditionLocal].annotation ~= 0, "binding annotation retained")
		sert.eq(condition:childCount(condition.arena:listAt(condition.arena.nodes[condition.root].body, 1)), 3)
	end)

	test("walks large arena child collections with caching and exercises Diagnostics.locationCursor", function()
		local Diagnostics = require("../src/Internal/Diagnostics")
		local UpstreamAstAdapter = require("./UpstreamAstAdapter")

		local richSrc = [[
@native
local function outer(p: number): number
	for i: number = 1, 2 do
		local f = function(q: number): number
			return q + p
		end
		if i > 0 then
			return f(i)
		end
	end
	return p
end

type ManyArgs = (a: number, b: string, c: boolean, d: any, e: number, ...string) -> (number, ...boolean)

local tbl = { [1] = 10, a = 20, b = 30, c = 40, d = 50 }

local v1: number, v2: string, v3: boolean, v4: number, v5: string = 1, "a", true, 2, "b"

return outer(tbl.a + v1)
]]
		local parsed = Ouro.parse(richSrc)
		sert.eq(parsed.status, "ok")

		local root = parsed.root
		local fnTypeId = parsed.arena.nodes[parsed:childAt(root, 2)].type
		local localTblId = parsed:childAt(root, 3)
		local tblId = parsed.arena.nodes[localTblId].values
			and parsed.arena:listAt(parsed.arena.nodes[localTblId].values, 1)
		local multiLocalId = parsed:childAt(root, 4)

		-- Trigger collectChildren + _childCache across >4 argNames (+ tail), >4 table items, and >4 typed locals
		local fnChildren = parsed:childCount(fnTypeId)
		sert.eq(fnChildren, 12)
		sert.eq(parsed:childAt(fnTypeId, 1) ~= 0, true)
		sert.eq(parsed:childAt(fnTypeId, fnChildren) ~= 0, true)
		sert.eq(parsed:childCount(fnTypeId), fnChildren)
		sert.eq(parsed:childAt(fnTypeId, fnChildren + 1), 0)

		local tblChildren = parsed:childCount(tblId)
		sert.eq(tblChildren, 10)
		sert.eq(parsed:childAt(tblId, 1) ~= 0, true)
		sert.eq(parsed:childAt(tblId, tblChildren) ~= 0, true)
		sert.eq(parsed:childCount(tblId), tblChildren)

		local multiChildren = parsed:childCount(multiLocalId)
		expect(multiChildren >= 10, "5 typed locals + 5 values")
		sert.eq(parsed:childAt(multiLocalId, 1) ~= 0, true)
		sert.eq(parsed:childAt(multiLocalId, multiChildren) ~= 0, true)
		sert.eq(parsed:childCount(multiLocalId), multiChildren)

		local astTable = assert(Ouro.Ast.toTables(parsed))
		sert.eq(#astTable.body, 5)
		local upstreamTbl = assert(UpstreamAstAdapter.toTables(parsed))
		sert.eq(#upstreamTbl.body, 5)

		-- Exercise Diagnostics.locationCursor forward (+1, +2+ binary search), backward (-1, -2+), and single-line spans
		local lineStarts = { 0, 10, 20, 30, 40, 50 }
		local loc1, idx1 = Diagnostics.locationCursor(lineStarts, 12, 15, 1)
		sert.eq(loc1, "1,2 - 1,5")
		sert.eq(idx1, 2)
		local loc2, idx2 = Diagnostics.locationCursor(lineStarts, 42, 48, 2)
		sert.eq(loc2, "4,2 - 4,8")
		sert.eq(idx2, 5)
		local loc3, idx3 = Diagnostics.locationCursor(lineStarts, 31, 35, 5)
		sert.eq(loc3, "3,1 - 3,5")
		sert.eq(idx3, 4)
		local loc4, idx4 = Diagnostics.locationCursor(lineStarts, 2, 14, 5)
		sert.eq(loc4, "0,2 - 1,4")
		sert.eq(idx4, 2)
	end)

	test("covers ParseResult visit, forEachChild, Ouro.Bytecode.verify/serialize, and Ouro.load validation", function()
		local richAstSrc = [[
if local condVal: number = 1 then
	local a: number, b: string = 10, "hi"
	local t = { [1 + 1] = a, key = b, 42 }
	type Fn = (p: number, ...string) -> (boolean, ...number)
	local f: Fn = function(p: number, ...: string)
		return p > 0, 1
	end
	return f(t.key == "hi" and 1 or 0)
end
return nil
]]
		local parsed = Ouro.parse(richAstSrc, { profile = "experimental" })
		sert.eq(parsed.status, "ok")

		-- forEachChild boundary cases and early return=false pruning across all child categories
		local zeroVisits = 0
		parsed:forEachChild(0, function()
			zeroVisits += 1
			return true
		end)
		parsed:forEachChild(999999, function()
			zeroVisits += 1
			return true
		end)
		sert.eq(zeroVisits, 0)
		sert.eq(parsed:childCount(999999), 0)
		local r0, r1 = parsed:range(999999)
		sert.eq(r0, 0)
		sert.eq(r1, 0)

		-- Leaf node (AstExprConstantNil) has no child ops
		local rootChildren: { number } = {}
		parsed:forEachChild(parsed.root, function(cid)
			rootChildren[#rootChildren + 1] = cid
			return true
		end)
		local lastRet = rootChildren[#rootChildren]
		local nilLeaf = parsed:childAt(lastRet, 1)
		local leafChildVisits = 0
		parsed:forEachChild(nilLeaf, function()
			leafChildVisits += 1
			return true
		end)
		sert.eq(leafChildVisits, 0)

		-- Stop early on OP_LIST (root block statements)
		local listEarly = 0
		parsed:forEachChild(parsed.root, function()
			listEarly += 1
			return false
		end)
		sert.eq(listEarly, 1)

		-- Stop early on OP_NODE (AstStatIf -> condition, thenbody, conditionLocal)
		local ifId = rootChildren[1]
		local ifBodyId = parsed:childAt(ifId, 2)
		sert.eq(parsed:childCount(ifId), 3)
		local bindingEarly = 0
		parsed:forEachChild(ifId, function()
			bindingEarly += 1
			return false
		end)
		sert.eq(bindingEarly, 1)

		-- Stop early on OP_BINDING_LIST, OP_ITEMS (key & value), and OP_TYPELIST (elem & tail)
		local ifStmts: { number } = {}
		parsed:forEachChild(ifBodyId, function(cid)
			ifStmts[#ifStmts + 1] = cid
			return true
		end)
		local localMultiId = ifStmts[1]
		local blCount = 0
		parsed:forEachChild(localMultiId, function()
			blCount += 1
			return false
		end)
		sert.eq(blCount, 1)

		local tblLocalId = ifStmts[2]
		local tblExprId = parsed:childAt(tblLocalId, 1)
		local itemKeyStop = 0
		parsed:forEachChild(tblExprId, function()
			itemKeyStop += 1
			return false
		end)
		sert.eq(itemKeyStop, 1)
		local itemValStop = 0
		parsed:forEachChild(tblExprId, function()
			itemValStop += 1
			return itemValStop < 2
		end)
		sert.eq(itemValStop, 2)

		local typeAliasId = ifStmts[3]
		local fnTypeId = parsed.arena.nodes[typeAliasId].type
		local tlElemStop = 0
		parsed:forEachChild(fnTypeId, function()
			tlElemStop += 1
			return false
		end)
		sert.eq(tlElemStop, 1)
		local tlTailStop = 0
		parsed:forEachChild(fnTypeId, function()
			tlTailStop += 1
			return tlTailStop < 2
		end)
		sert.eq(tlTailStop, 2)

		-- AstStatReturn -> OP_LIST inside forEachChild
		local retStatId = ifStmts[5]
		local retStop = 0
		parsed:forEachChild(retStatId, function()
			retStop += 1
			return false
		end)
		sert.eq(retStop, 1)
		-- OP_NODE stop early via AstStatLocalFunction / AstTypeAlias -> type
		local aliasStop = 0
		parsed:forEachChild(typeAliasId, function()
			aliasStop += 1
			return false
		end)
		sert.eq(aliasStop, 1)

		-- visit with empty visitor, root == 0, full enter/leave, and enter returning false
		parsed:visit({})
		local emptyRoot: any = { root = 0 }
		parsed.visit(emptyRoot, function(): boolean?
			return nil
		end)

		local enterCount, leaveCount = 0, 0
		parsed:visit({
			enter = function(nid, _kind, depth)
				enterCount += 1
				if nid == tblExprId then
					expect(depth > 0, "positive depth inside block")
					return false
				end
				return true
			end,
			leave = function()
				leaveCount += 1
			end,
		})
		expect(enterCount > 10 and enterCount == leaveCount, "balanced enter and leave with pruning")

		-- Ouro.Bytecode.verify & Ouro.Bytecode.serialize public entrypoints
		local bc = assert(Ouro.compile("local t = { a = 1 }; return t.a"))
		local okV, errV = Ouro.Bytecode.verify(bc)
		sert.eq(okV, true)
		sert.eq(errV, nil)
		local mod = assert(Ouro.Bytecode.deserialize(bc))
		local reBc, serErr = Ouro.Bytecode.serialize(mod)
		sert.eq(serErr, nil)
		sert.eq(Ouro.Bytecode.verify(assert(reBc)), true)

		-- Ouro.load validation paths
		sert.throws(function()
			Ouro.load("return 1", "bad" :: any)
		end, "invalid load options")
		sert.throws(function()
			Ouro.load("return 1", { name = 123 :: any })
		end, "invalid chunk name")
		sert.throws(function()
			Ouro.load("return 1", { mode = "invalid" :: any })
		end, "invalid load mode")
		sert.throws(function()
			Ouro.load(123 :: any)
		end, "expected source string")
		sert.throws(function()
			Ouro.load(buffer.fromstring(bc), { mode = "text" })
		end, "buffer cannot be loaded in text mode")
		local badComp, badCompErr = Ouro.load("local =", {
			compile = {
				encoder = function(op)
					return op
				end,
			},
		})
		sert.eq(badComp, nil)
		expect(string.find(tostring(badCompErr), "^%[string") ~= nil, tostring(badCompErr))

		sert.throws(function()
			Ouro.load(mod, { mode = "text" })
		end, "ProtoModule")
		sert.throws(function()
			Ouro.load("return 1", { unknownOption = true } :: any)
		end, "unknown load option")
		sert.throws(function()
			Ouro.Bytecode.verify(bc, 123 :: any)
		end, "invalid bytecode decoder")
	end)

	test("provides safe-by-default Ouro.run and reusable Ouro.sandbox handles across presets", function()
		-- One-liner Ouro.run with args, globals, syntax errors, runtime errors, and infinite-loop protection
		local okAdd, sumVal = Ouro.run("local a, b = ...\nreturn a + b", nil, 20, 22)
		sert.eq(okAdd, true)
		sert.eq(sumVal, 42)

		local okGlob, globVal = Ouro.run("return base + bonus", {
			globals = { base = 40, bonus = 2 },
		})
		sert.eq(okGlob, true)
		sert.eq(globVal, 42)

		local okSyn, synErr = Ouro.run("local x =")
		sert.eq(okSyn, false)
		expect(type(synErr) == "string" and #(synErr :: string) > 0, tostring(synErr))

		local okLoop, loopErr = Ouro.run("while true do end", { preset = "strict" })
		sert.eq(okLoop, false)
		expect(
			string.find(tostring(loopErr), "instruction limit exceeded", 1, true) ~= nil
				or string.find(tostring(loopErr), "timeout", 1, true) ~= nil,
			tostring(loopErr)
		)

		-- Presets are transparent and frozen
		sert.eq(table.isfrozen(Ouro.PRESETS), true)
		sert.eq(Ouro.PRESETS.strict.allowDirectives, false)
		sert.eq(Ouro.PRESETS.balanced.allowDirectives, false)
		sert.eq(Ouro.PRESETS.trusted.allowDirectives, true)
		sert.eq(Ouro.PRESETS.trusted.instructionLimit, nil)
		sert.eq(Ouro.PRESETS.trusted.resourceLimits, nil)

		-- Strict preset omits debug/os/coroutine; balanced omits debug; trusted includes all stdlib
		local okStrictDbg, strictDbg = Ouro.run("return debug == nil and os == nil and coroutine == nil", {
			preset = "strict",
		})
		sert.eq(okStrictDbg, true)
		sert.eq(strictDbg, true)

		local okBalDbg, balDbg = Ouro.run("return debug == nil and os ~= nil and coroutine ~= nil")
		sert.eq(okBalDbg, true)
		sert.eq(balDbg, true)

		local okTrustDbg, trustDbg = Ouro.run("return debug ~= nil and os ~= nil", { preset = "trusted" })
		sert.eq(okTrustDbg, true)
		sert.eq(trustDbg, true)

		-- Reusable Sandbox handle: get, set, run, load, compile, reset, fork with independent PCG32 RNG
		local sb = Ouro.sandbox({
			preset = "balanced",
			globals = { multiplier = 3 },
			instructionLimit = 5_000,
		})
		sert.eq(sb.preset, "balanced")
		sert.eq(sb.readOnly, false)
		sert.eq(sb.allowDirectives, false)
		sert.eq(sb:get("multiplier"), 3)
		sb:set("offset", 6)
		sert.eq(sb:get("offset"), 6)

		local okSbRun, sbVal = sb:run("local x = ...; lastVal = x * multiplier + offset; return lastVal", nil, 12)
		sert.eq(okSbRun, true)
		sert.eq(sbVal, 42)
		sert.eq(sb:get("lastVal"), 42)

		-- Fork starts clean without guest mutations from parent and has independent PCG32 RNG
		local childA = sb:fork({ globals = { tag = "A" } })
		local childB = sb:fork({ globals = { tag = "B" } })
		local okA, aLast, aTag, aMul = childA:run("leaked = 1; math.randomseed(42); return lastVal, tag, multiplier")
		sert.eq(okA, true)
		sert.eq(aLast, nil)
		sert.eq(aTag, "A")
		sert.eq(aMul, 3)

		local okB, bLeak, bTag = childB:run("return leaked, tag")
		sert.eq(okB, true)
		sert.eq(bLeak, nil)
		sert.eq(bTag, "B")

		-- Multi-level fork retains childA's explicit globals without leaking guest mutations
		local grandChild = childA:fork()
		local okG, gTag, gLeak = grandChild:run("return tag, leaked")
		sert.eq(okG, true)
		sert.eq(gTag, "A")
		sert.eq(gLeak, nil)

		-- Independent RNG across forks
		local rngA = sb:fork()
		local rngB = sb:fork()
		local okR1, r1 = rngA:run("math.randomseed(100); return math.random(1, 1000000)")
		local okR2, r2 = rngB:run("math.randomseed(100); return math.random(1, 1000000)")
		sert.eq(okR1, true)
		sert.eq(okR2, true)
		sert.eq(r1, r2)

		-- Sandbox:load + Sandbox:reset + Sandbox:compile + binary bytecode execution
		local burnFn = assert(sb:load("local s = 0; for i = 1, 200 do s += i end; return s", {
			name = "=burn",
			instructionLimit = 2_000,
		}))
		sert.eq(burnFn(), 20100)
		sb:resetBudgets()
		sert.eq(burnFn(), 20100)
		sert.eq(sb:get("lastVal"), 42)
		sb:resetEnv()
		sert.eq(sb:get("lastVal"), nil)
		sert.eq(sb:get("multiplier"), 3)
		sert.eq(sb:get("offset"), 6)
		sb:reset()
		sert.eq(burnFn(), 20100)

		local sbBc = assert(sb:compile("local n = ...; return n * multiplier"))
		local okBin, binVal = sb:run(buffer.fromstring(sbBc), nil, 14)
		sert.eq(okBin, true)
		sert.eq(binVal, 42)
		local binLoaded = assert(sb:load(sbBc, { mode = "binary" }))
		sert.eq(binLoaded(10), 30)

		-- Read-only sandbox rejects guest writes and :set
		local roSb = Ouro.sandbox({ readOnly = true, globals = { k = 7 } })
		sert.eq(roSb.readOnly, true)
		sert.throws(function()
			roSb:set("k", 9)
		end, "read-only")
		local okRoWrite = roSb:run("x = 1")
		sert.eq(okRoWrite, false)
		local okRoRead, roVal = roSb:run("return k")
		sert.eq(okRoRead, true)
		sert.eq(roVal, 7)

		-- Disabling preset limits explicitly with false works
		local okNoLim, noLimVal = Ouro.run("return #('a'):rep(100000)", {
			preset = "strict",
			resourceLimits = false,
		})
		sert.eq(okNoLim, true)
		sert.eq(noLimVal, 100000)

		-- Resource limit merging on non-trusted presets preserves sibling caps
		local okMerged, mergedErr = Ouro.run("return string.find(string.rep('a', 60000), '.-b')", {
			preset = "balanced",
			resourceLimits = { maxStringLength = 100_000 },
		})
		sert.eq(okMerged, false)
		expect(string.find(tostring(mergedErr), "pattern complexity", 1, true) ~= nil, tostring(mergedErr))

		-- Invalid caller arguments always throw immediately
		sert.throws(function()
			Ouro.run(123 :: any)
		end, "bad argument #1")
		sert.throws(function()
			Ouro.run("return 1", { preset = "bogus" :: any })
		end, "unknown sandbox preset")
		sert.throws(function()
			Ouro.run("return 1", { unknownField = true } :: any)
		end, "unknown run option")
		sert.throws(function()
			Ouro.sandbox({ instructionLimit = -5 })
		end, "invalid instructionLimit")
		sert.throws(function()
			Ouro.sandbox({ libraries = { "nonexistent_lib" } })
		end, "unknown standard library")
		sert.throws(function()
			sb:get(123 :: any)
		end, "string expected")
		sert.throws(function()
			sb:set(123 :: any, 1)
		end, "string expected")
		sert.throws(function()
			sb:load("return 1", { unknownKey = 1 } :: any)
		end, "unknown sandbox load option")
		sert.throws(function()
			Ouro.load("return 1", { compile = { bogusCompileKey = true } :: any })
		end, "Unknown CompileOptions")

		-- Sandbox:set globals are inherited by :fork() without mutating sibling forks or leaking guest writes
		local cfgParent = Ouro.sandbox({ globals = { base = 10 } })
		cfgParent:set("added", 5)
		cfgParent:run("guestOnly = 999")
		local cfgChild = cfgParent:fork({ globals = { extra = 1 } })
		cfgParent:set("laterParent", 2)
		cfgChild:set("childAdded", 7)
		local cfgGrand = cfgChild:fork()
		local okCfg1, cBase, cAdded, cExtra, cGuest, cLater =
			cfgChild:run("return base, added, extra, guestOnly, laterParent")
		sert.eq(okCfg1, true)
		sert.eq(cBase, 10)
		sert.eq(cAdded, 5)
		sert.eq(cExtra, 1)
		sert.eq(cGuest, nil)
		sert.eq(cLater, nil)
		local okCfg2, gAdded, gChildAdded = cfgGrand:run("return added, childAdded")
		sert.eq(okCfg2, true)
		sert.eq(gAdded, 5)
		sert.eq(gChildAdded, 7)

		-- Read-only sandboxes, forks, and Ouro.run isolate PCG32 RNG state independently
		local roA = Ouro.sandbox({ readOnly = true })
		local roB = Ouro.sandbox({ readOnly = true })
		local _, expectedSeq = Ouro.run("math.randomseed(777); math.random(1, 1000000); return math.random(1, 1000000)")
		roB:run("math.randomseed(777); math.random(1, 1000000)")
		roA:run("math.randomseed(12345)")
		local _, roBNext = roB:run("return math.random(1, 1000000)")
		sert.eq(roBNext, expectedSeq)

		local roParent = Ouro.sandbox({ readOnly = true, globals = { v = 1 } })
		local roFork = roParent:fork()
		local roForkOv = roParent:fork({ globals = { v = 2 } })
		sert.eq(roForkOv:get("v"), 2)
		roParent:run("math.randomseed(777); math.random(1, 1000000)")
		roFork:run("math.randomseed(12345)")
		local _, roParentNext = roParent:run("return math.random(1, 1000000)")
		sert.eq(roParentNext, expectedSeq)

		local roHostParent = Ouro.sandbox({ readOnly = true, inheritHost = true })
		local roHostFork = roHostParent:fork()
		roHostParent:run("math.randomseed(777); math.random(1, 1000000)")
		roHostFork:run("math.randomseed(12345)")
		local _, roHostNext = roHostParent:run("return math.random(1, 1000000)")
		sert.eq(roHostNext, expectedSeq)

		Ouro.run("math.randomseed(777)", { readOnly = true })
		local _, roRun1 = Ouro.run("return math.random(1, 1000000)", { readOnly = true })
		Ouro.run("math.randomseed(777)", { readOnly = true })
		local _, roRun2 = Ouro.run("return math.random(1, 1000000)", { readOnly = true })
		expect(roRun1 ~= roRun2, "Ouro.run({ readOnly = true }) must not share preset RNG state")

		-- Explicit allowDirectives overrides inherited compile.allowDirectives across sandbox, fork, load, and compile
		local dirSrc = "--!optimize 2\nlocal function f(x) return x + 1 end\nreturn f(41)"
		local bcDirTrue = assert(Ouro.compile(dirSrc, { optimizationLevel = 0, allowDirectives = true }))
		local bcDirFalse = assert(Ouro.compile(dirSrc, { optimizationLevel = 0, allowDirectives = false }))
		expect(bcDirTrue ~= bcDirFalse, "expected directive to alter compiled bytecode")

		local sbDirOverride = Ouro.sandbox({
			allowDirectives = true,
			compile = { allowDirectives = false, optimizationLevel = 0 },
		})
		sert.eq(sbDirOverride.allowDirectives, true)
		sert.eq(assert(sbDirOverride:compile(dirSrc)), bcDirTrue)

		local sbDirBase = Ouro.sandbox({ compile = { allowDirectives = false, optimizationLevel = 0 } })
		local sbDirChild = sbDirBase:fork({ allowDirectives = true })
		sert.eq(sbDirChild.allowDirectives, true)
		sert.eq(assert(sbDirChild:compile(dirSrc)), bcDirTrue)
		sert.eq(assert(sbDirBase:compile(dirSrc, { allowDirectives = true })), bcDirTrue)

		-- Eager CompileOptions validation across sandbox, run, load (including binary mode), and sandbox:compile
		local binBc = assert(Ouro.compile("return 1"))
		local badCompileOpts: { any } = {
			"not_a_table",
			{ bogusKey = 1 },
			{ optimizationLevel = 99 },
			{ debugLevel = -1 },
			{ typeInfoLevel = 2 },
			{ coverageLevel = 3 },
			{ vectorPrecision = 2 },
			{ vectorLib = 123 },
			{ vectorCtor = 123 },
			{ vectorType = 123 },
			{ mutableGlobals = "bad" },
			{ mutableGlobals = { 123 } },
			{ libraryMemberTypeCb = "bad" },
			{ libraryMemberConstantCb = "bad" },
			{ dumpFlags = -1 },
			{ encoder = 123 },
			{ flags = "bad" },
			{ flags = { foo = "bad" } },
			{ flags = { foo = -1 } },
			{ parse = "bad" },
			{ maxInstructions = 0 },
			{ allowDirectives = "yes" },
		}
		for _, badOpt in badCompileOpts do
			sert.throws(function()
				Ouro.sandbox({ compile = badOpt })
			end)
			sert.throws(function()
				Ouro.run(binBc, { mode = "binary", compile = badOpt })
			end)
			sert.throws(function()
				Ouro.load(binBc, { mode = "binary", compile = badOpt })
			end)
		end
		sert.throws(function()
			sb:compile("return 1", { optimizationLevel = 99 })
		end)
		sert.throws(function()
			Ouro.run(binBc, { mode = "binary", libraries = { "nonexistent_lib" } })
		end, "unknown standard library")

		-- Sandbox:resetBudgets() resets budgets on closures defined via Sandbox:run() while keeping globals, and Sandbox:reset() resets both
		local sbRunReset = Ouro.sandbox({ instructionLimit = 500 })
		local okDef, errDef = sbRunReset:run("function step() local s = 0 for i = 1, 60 do s += i end return s end")
		expect(okDef, tostring(errDef))
		for iter = 1, 8 do
			sbRunReset:resetBudgets()
			local okStep, valStep = sbRunReset:run("return step()")
			expect(okStep and valStep == 1830, `Sandbox:run resetBudgets failed at iter {iter}: {tostring(valStep)}`)
		end

		local sbInnerReset = Ouro.sandbox({ instructionLimit = 500 })
		local makeStep: any =
			assert(sbInnerReset:load("return function() local s = 0 for i = 1, 60 do s += i end return s end"))
		local innerStep: any = makeStep()
		makeStep = nil
		local gcFn: any = (getfenv() :: any).collectgarbage
		local canCollect = type(gcFn) == "function" and pcall(gcFn, "collect")
		if canCollect then
			local _okGc = pcall(gcFn, "collect")
		end
		for iter = 1, 8 do
			sbInnerReset:reset()
			local okStep, valStep = pcall(innerStep)
			expect(
				okStep and valStep == 1830,
				`Sandbox:load inner closure reset failed at iter {iter}: {tostring(valStep)}`
			)
		end

		-- Dead contexts are not retained after closures become unreachable
		innerStep = nil
		if canCollect then
			for _ = 1, 4 do
				local _okGc = pcall(gcFn, "collect")
			end
			local retainedCount = 0
			local innerCtxs = (sbInnerReset :: any)._contexts
			if innerCtxs ~= nil then
				for _ in innerCtxs do
					retainedCount += 1
				end
			end
			sert.eq(retainedCount, 0)
		end

		local sbEph = Ouro.sandbox({ instructionLimit = 500 })
		for i = 1, 20 do
			local okE, valE = sbEph:run("return " .. tostring(i))
			expect(okE and valE == i)
		end
		if canCollect then
			for _ = 1, 4 do
				local _okGc = pcall(gcFn, "collect")
			end
			local ephCount = 0
			local ephCtxs = (sbEph :: any)._contexts
			if ephCtxs ~= nil then
				for _ in ephCtxs do
					ephCount += 1
				end
			end
			sert.eq(ephCount, 0)
		end

		-- Sandbox:reset() with maxMemoryBytes after outer GC and from active host/interrupt callbacks
		local sbMemReset = Ouro.sandbox({
			instructionLimit = false,
			timeout = false,
			resourceLimits = { maxMemoryBytes = 1024, maxStringLength = 512 },
		})
		local makeAlloc: any = assert(sbMemReset:load([[
			return function()
				local s = string.rep("x", 300)
				return #s
			end
		]]))
		local allocFn: any = makeAlloc()
		makeAlloc = nil
		if canCollect then
			local _okGc = pcall(gcFn, "collect")
		end
		for iter = 1, 6 do
			sbMemReset:reset()
			local okMem, nMem = pcall(allocFn)
			expect(okMem and nMem == 300, `Sandbox:reset maxMemoryBytes failed at iter {iter}: {tostring(nMem)}`)
		end

		local sbCbReset: any
		sbCbReset = Ouro.sandbox({
			instructionLimit = 200,
			globals = {
				resetNow = function()
					sbCbReset:reset()
				end,
			},
		})
		local okCb, valCb = sbCbReset:run([[
			local total = 0
			for _ = 1, 10 do
				for i = 1, 20 do total += i end
				resetNow()
			end
			return total
		]])
		expect(okCb and valCb == 2100, `Sandbox:reset inside host callback failed: {tostring(valCb)}`)

		local sbIntReset: any
		local intResets = 0
		sbIntReset = Ouro.sandbox({
			instructionLimit = 200,
			interruptInterval = 50,
			interrupt = function(): boolean?
				if intResets < 10 then
					intResets += 1
					sbIntReset:reset()
				end
				return nil
			end,
		})
		local okInt, valInt = sbIntReset:run("local s = 0 for i = 1, 100 do s += i end return s")
		expect(okInt and valInt == 5050, `Sandbox:reset inside interrupt failed: {tostring(valInt)}`)

		-- Sandbox:set(name, nil) revokes custom, inherited, and stdlib globals and propagates across forks
		local sbCustomRevoke = Ouro.sandbox({ libraries = { "base" }, globals = { secret = 42 } })
		sert.eq(sbCustomRevoke:get("secret"), 42)
		sbCustomRevoke:set("secret", nil)
		sert.eq(sbCustomRevoke:get("secret"), nil)
		local okRev1, valRev1 = sbCustomRevoke:run("return secret")
		expect(okRev1 and valRev1 == nil, `custom global not revoked: {tostring(valRev1)}`)

		local sbStdRevoke = Ouro.sandbox()
		expect(sbStdRevoke:get("print") ~= nil)
		sbStdRevoke:set("print", nil)
		sert.eq(sbStdRevoke:get("print"), nil)
		local okRev2, valRev2 = sbStdRevoke:run("return print")
		expect(okRev2 and valRev2 == nil, `stdlib global not revoked: {tostring(valRev2)}`)

		local childRev = sbStdRevoke:fork()
		sert.eq(childRev:get("print"), nil)
		local okRev3, valRev3 = childRev:run("return print")
		expect(okRev3 and valRev3 == nil, `fork did not inherit revocation: {tostring(valRev3)}`)

		local roRev = sbStdRevoke:fork({ readOnly = true })
		sert.eq(roRev:get("print"), nil)
		local okRev4, valRev4 = roRev:run("return print")
		expect(okRev4 and valRev4 == nil, `readOnly fork did not inherit revocation: {tostring(valRev4)}`)

		local roHostRev = sbStdRevoke:fork({ readOnly = true, inheritHost = true })
		sert.eq(roHostRev:get("print"), nil)
		local okRev5, valRev5 = roHostRev:run("return print")
		expect(okRev5 and valRev5 == nil, `readOnly inheritHost fork did not inherit revocation: {tostring(valRev5)}`)

		local restoredFork = sbStdRevoke:fork({
			globals = {
				print = function()
					return "restored"
				end,
			},
		})
		local okRev6, valRev6 = restoredFork:run("return print()")
		expect(okRev6 and valRev6 == "restored")

		sbStdRevoke:set("print", function()
			return "unhidden"
		end)
		local okRev7, valRev7 = sbStdRevoke:run("return print()")
		expect(okRev7 and valRev7 == "unhidden")

		local parentSecret = Ouro.sandbox({ globals = { secret = 99 } })
		local childSecret = parentSecret:fork()
		childSecret:set("secret", nil)
		sert.eq(childSecret:get("secret"), nil)
		sert.eq(parentSecret:get("secret"), 99)

		-- Non-array libraries maps and sparse arrays are rejected
		sert.throws(function()
			Ouro.sandbox({ libraries = { foo = "math" } :: any })
		end, "invalid libraries")
		sert.throws(function()
			Ouro.sandbox({ libraries = { [1] = "math", [3] = "string" } :: any })
		end, "invalid libraries")
		sert.throws(function()
			Ouro.run("return 1", { libraries = { foo = "math" } :: any })
		end, "invalid libraries")
		sert.throws(function()
			Ouro.VM.createEnvironment({ libraries = { foo = "math" } :: any })
		end, "invalid libraries")
		sert.throws(function()
			Ouro.VM.createEnvironment({ libraries = { [0] = "math" } :: any })
		end, "invalid libraries")

		-- Validation errors across Ouro public entrypoints point to caller, not internal src/ files
		local loadedForClone = assert(Ouro.load("return 1"))
		local errLocationCases: { { name: string, fn: () -> () } } = {
			{
				name = "Ouro.run bad compile",
				fn = function()
					Ouro.run("return 1", { preset = "strict", compile = { bogus = true } :: any })
				end,
			},
			{
				name = "Ouro.run bad compile.parse",
				fn = function()
					Ouro.run("return 1", { compile = { parse = { bogus = true } :: any } })
				end,
			},
			{
				name = "Ouro.run unknown compile.flags",
				fn = function()
					Ouro.run("return 1", { compile = { flags = { UnknownFlag = true } } })
				end,
			},
			{
				name = "Ouro.run bad key",
				fn = function()
					Ouro.run("return 1", { bogus = true } :: any)
				end,
			},
			{
				name = "Ouro.VM.run bad compile",
				fn = function()
					Ouro.run("return 1", { compile = { bogus = true } :: any })
				end,
			},
			{
				name = "Ouro.sandbox bad compile",
				fn = function()
					Ouro.sandbox({ compile = { bogus = true } :: any })
				end,
			},
			{
				name = "Ouro.load bad compile",
				fn = function()
					Ouro.load("return 1", { compile = { bogus = true } :: any })
				end,
			},
			{
				name = "sb:load bad compile",
				fn = function()
					sb:load("return 1", { compile = { bogus = true } :: any })
				end,
			},
			{
				name = "sb:load bad parse",
				fn = function()
					sb:load("return 1", { compile = { parse = { bogus = true } :: any } })
				end,
			},
			{
				name = "sb:compile bad compile",
				fn = function()
					sb:compile("return 1", { bogus = true } :: any)
				end,
			},
			{
				name = "sb:compile bad source",
				fn = function()
					sb:compile(123 :: any)
				end,
			},
			{
				name = "sb:fork bad compile",
				fn = function()
					sb:fork({ compile = { bogus = true } :: any })
				end,
			},
			{
				name = "Ouro.compile bad source",
				fn = function()
					Ouro.compile(123 :: any)
				end,
			},
			{
				name = "Ouro.compile bad opts",
				fn = function()
					Ouro.compile("return 1", { bogus = true } :: any)
				end,
			},
			{
				name = "Ouro.parse bad source",
				fn = function()
					Ouro.parse(123 :: any)
				end,
			},
			{
				name = "Ouro.parse bad opts",
				fn = function()
					Ouro.parse("return 1", { bogus = true } :: any)
				end,
			},
			{
				name = "Ouro.newContext bad opts",
				fn = function()
					Ouro.newContext({ bogus = true } :: any)
				end,
			},
			{
				name = "Ouro.Profiles.resolve unknown",
				fn = function()
					Ouro.Profiles.resolve("bogus" :: any)
				end,
			},
			{
				name = "Ouro.Bytecode.verify bad arg",
				fn = function()
					Ouro.Bytecode.verify(123 :: any)
				end,
			},
			{
				name = "Ouro.VM.cloneFunction bad opts",
				fn = function()
					Ouro.VM.cloneFunction(loadedForClone, { bogus = true } :: any)
				end,
			},
		}
		for _, tc in errLocationCases do
			local okCall, errMsg = pcall(tc.fn)
			sert.eq(okCall, false, tc.name .. " must throw")
			local sErr = tostring(errMsg)
			expect(string.find(sErr, "src/", 1, true) == nil, `{tc.name} leaked internal src/ path: {sErr}`)
			expect(string.find(sErr, "Package.spec", 1, true) ~= nil, `{tc.name} did not point at caller: {sErr}`)
		end
	end)

	test("supports ParseResult:text, formatDiagnostic, and formatDiagnostics ergonomics", function()
		local src = "local alpha = 10\nlocal beta = alpha + 2\nreturn beta"
		local parsed = Ouro.parse(src)
		sert.eq(parsed.status, "ok")
		sert.eq(parsed:text(parsed.root), src)
		sert.eq(parsed:text(0), "")
		sert.eq(parsed:text(999999), "")
		local firstStmt = parsed:childAt(parsed.root, 1)
		sert.eq(parsed:text(firstStmt), "local alpha = 10")
		sert.eq(parsed:formatDiagnostics(), "")
		sert.throws(function()
			parsed:text(-1)
		end, "non-negative integer")

		local badSrc = "local a = 1\n\tlocal b = )\nreturn a"
		local badParsed = Ouro.parse(badSrc)
		sert.eq(badParsed.status, "syntaxError")
		expect(#badParsed.diagnostics >= 1, "expected syntax diagnostic")
		local formatted = badParsed:formatDiagnostic(badParsed.diagnostics[1])
		expect(string.find(formatted, "line 2, col ", 1, true) ~= nil, formatted)
		expect(string.find(formatted, "[syntax]", 1, true) ~= nil, formatted)
		expect(string.find(formatted, "2 | \tlocal b = )", 1, true) ~= nil, formatted)
		expect(string.find(formatted, "\t          ^", 1, true) ~= nil, formatted)
		sert.eq(badParsed:formatDiagnostics(), formatted)

		-- CRLF and empty-source diagnostic formatting edge cases
		local crlfParsed = Ouro.parse("local x = 1\r\nlocal y = )\r\n")
		local crlfFmt = crlfParsed:formatDiagnostics()
		expect(string.find(crlfFmt, "\r", 1, true) == nil, "CRLF stripped in snippet")
		expect(string.find(crlfFmt, "line 2,", 1, true) ~= nil, crlfFmt)

		local emptyParsed = Ouro.parse("")
		local manualFmt = emptyParsed:formatDiagnostic({ start = 0, finish = 0, message = "empty", code = "syntax" })
		expect(string.find(manualFmt, "line 1, col 1 [syntax]: empty", 1, true) ~= nil, manualFmt)
		sert.throws(function()
			emptyParsed:formatDiagnostic("bad" :: any)
		end, "Diagnostic table")
	end)

	test("handles malformed Verifier capture and LOADKX edges plus standalone VM env error paths", function()
		local BytecodeBuilder = require("../src/Internal/BytecodeBuilder")
		local BytecodeDefs = require("../src/Internal/BytecodeDefs")
		local Opcodes = BytecodeDefs.Opcodes
		local Tags = BytecodeDefs.Tags
		local Captures = BytecodeDefs.Captures

		local function verifyMod(mod: any): (boolean, string?)
			local ok, err = Ouro.Bytecode.verify(mod)
			return ok, err
		end

		local function makeSingleProtoMod(
			code: { number },
			maxstack: number,
			nups: number,
			kTypes: { number }?,
			kValues: { any }?
		): any
			return {
				version = Tags.LBC_VERSION_TARGET,
				mainid = 0,
				strings = {},
				protos = {
					{
						id = 0,
						maxstacksize = maxstack,
						numparams = 0,
						nups = nups,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = code,
						kTypes = kTypes or {},
						kValues = kValues or {},
						p = {},
					},
				},
			}
		end

		local function encodeAbc(op: number, a: number, b: number, c: number): number
			return bit32.bor(op, bit32.lshift(a, 8), bit32.lshift(b, 16), bit32.lshift(c, 24))
		end

		local function encodeAd(op: number, a: number, d: number): number
			return bit32.bor(op, bit32.lshift(a, 8), bit32.lshift(bit32.band(d, 0xffff), 16))
		end

		-- Bad LOP_LOADKX constant index/type
		local okLkBadIdx, errLkBadIdx = verifyMod(makeSingleProtoMod({
			encodeAd(Opcodes.LOP_LOADKX, 0, 0),
			5,
			encodeAbc(Opcodes.LOP_RETURN, 0, 2, 0),
		}, 2, 0, { Tags.LBC_CONSTANT_NUMBER }, { 1 }))
		sert.eq(okLkBadIdx, false)
		expect(
			string.find(tostring(errLkBadIdx), "constant index out of bounds", 1, true) ~= nil,
			tostring(errLkBadIdx)
		)

		local okLkBadType, errLkBadType = verifyMod(makeSingleProtoMod({
			encodeAd(Opcodes.LOP_LOADKX, 0, 0),
			0,
			encodeAbc(Opcodes.LOP_RETURN, 0, 2, 0),
		}, 2, 0, { Tags.LBC_CONSTANT_TABLE }, { { {} } }))
		-- Try via binary bytecode with non-scalar LOP_LOADKX constant too
		local bcb = BytecodeBuilder.new()
		local childId = bcb:beginFunction(0, false)
		bcb:emitABC(Opcodes.LOP_RETURN, 0, 1, 0)
		bcb:endFunction(1, 0, 0)
		local mainId = bcb:beginFunction(0, false)
		local tblCid = bcb:addConstantTable({ keys = {}, constants = {}, length = 0, hasConstants = false })
		bcb:emitAD(Opcodes.LOP_LOADKX, 0, 0)
		bcb:emitAux(tblCid)
		bcb:emitABC(Opcodes.LOP_RETURN, 0, 2, 0)
		bcb:endFunction(2, 0, 0)
		bcb:setMainFunction(mainId)
		bcb:finalize()
		local okBinLk, errBinLk = Ouro.Bytecode.verify(bcb:getBytecode())
		sert.eq(okBinLk, false)
		expect(string.find(tostring(errBinLk), "LOADKX", 1, true) ~= nil, tostring(errBinLk))
		expect(okLkBadType == false or errLkBadType ~= nil, "non-scalar proto constant")
		expect(childId >= 0, "childId allocated")

		-- Out-of-bounds NEWCLOSURE capture register, capture upvalue, and invalid capture type
		local baseChild = {
			id = 0,
			maxstacksize = 1,
			numparams = 0,
			nups = 1,
			isvararg = false,
			flags = 0,
			linedefined = 1,
			code = { encodeAbc(Opcodes.LOP_RETURN, 0, 1, 0) },
			kTypes = {},
			kValues = {},
			p = {},
		}
		for _, capCase in
			{
				{
					op = encodeAbc(Opcodes.LOP_CAPTURE, Captures.LCT_VAL, 9, 0),
					sub = "capture register out of bounds",
				},
				{
					op = encodeAbc(Opcodes.LOP_CAPTURE, Captures.LCT_UPVAL, 5, 0),
					sub = "capture upvalue out of bounds",
				},
				{
					op = encodeAbc(Opcodes.LOP_CAPTURE, 99, 0, 0),
					sub = "invalid capture type",
				},
			}
		do
			local okCap, errCap = verifyMod({
				version = Tags.LBC_VERSION_TARGET,
				mainid = 2,
				strings = {},
				protos = {
					baseChild,
					{
						id = 1,
						maxstacksize = 2,
						numparams = 0,
						nups = 1,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = {
							encodeAd(Opcodes.LOP_NEWCLOSURE, 0, 0),
							capCase.op,
							encodeAbc(Opcodes.LOP_RETURN, 0, 2, 0),
						},
						kTypes = {},
						kValues = {},
						p = { 0 },
					},
					{
						id = 2,
						maxstacksize = 2,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = {
							encodeAbc(Opcodes.LOP_RETURN, 0, 1, 0),
						},
						kTypes = {},
						kValues = {},
						p = {},
					},
				},
			})
			sert.eq(okCap, false)
			expect(string.find(tostring(errCap), capCase.sub, 1, true) ~= nil, tostring(errCap))

			local function loadMod(mod: any): (any, string?)
				return Ouro.VM.loadProto(mod)
			end

			-- Also exercise VM.loadProto -> verifyAndPredecode on NEWCLOSURE capture error
			local okLoadCap, errLoadCap = loadMod({
				version = Tags.LBC_VERSION_TARGET,
				mainid = 2,
				strings = {},
				protos = {
					baseChild,
					{
						id = 1,
						maxstacksize = 2,
						numparams = 0,
						nups = 1,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = {
							encodeAd(Opcodes.LOP_NEWCLOSURE, 0, 0),
							capCase.op,
							encodeAbc(Opcodes.LOP_RETURN, 0, 2, 0),
						},
						kTypes = {},
						kValues = {},
						p = { 0 },
					},
					{
						id = 2,
						maxstacksize = 2,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = { encodeAbc(Opcodes.LOP_RETURN, 0, 1, 0) },
						kTypes = {},
						kValues = {},
						p = {},
					},
				},
			})
			sert.eq(okLoadCap, nil)
			expect(string.find(tostring(errLoadCap), capCase.sub, 1, true) ~= nil, tostring(errLoadCap))

			-- DUPCLOSURE capture error paths via VM.loadProto
			local okLoadDup, errLoadDup = loadMod({
				version = Tags.LBC_VERSION_TARGET,
				mainid = 2,
				strings = {},
				protos = {
					baseChild,
					{
						id = 1,
						maxstacksize = 2,
						numparams = 0,
						nups = 1,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = {
							encodeAd(Opcodes.LOP_DUPCLOSURE, 0, 0),
							capCase.op,
							encodeAbc(Opcodes.LOP_RETURN, 0, 2, 0),
						},
						kTypes = { Tags.LBC_CONSTANT_CLOSURE },
						kValues = { 0 },
						p = {},
					},
					{
						id = 2,
						maxstacksize = 2,
						numparams = 0,
						nups = 0,
						isvararg = false,
						flags = 0,
						linedefined = 1,
						code = { encodeAbc(Opcodes.LOP_RETURN, 0, 1, 0) },
						kTypes = {},
						kValues = {},
						p = {},
					},
				},
			})
			sert.eq(okLoadDup, nil)
			expect(string.find(tostring(errLoadDup), capCase.sub, 1, true) ~= nil, tostring(errLoadDup))
		end

		-- Bad LOP_LOADKX via VM.loadProto (exercises verifyAndPredecode scalar tag + bounds)
		local okLoadLk, errLoadLk = Ouro.VM.loadProto(makeSingleProtoMod({
			encodeAd(Opcodes.LOP_LOADKX, 0, 0),
			0,
			encodeAbc(Opcodes.LOP_RETURN, 0, 2, 0),
		}, 2, 0, { Tags.LBC_CONSTANT_TABLE }, { { length = 0, keys = {}, constants = {}, hasConstants = false } }))
		sert.eq(okLoadLk, nil)
		expect(errLoadLk ~= nil, "expected verifyAndPredecode failure on non-scalar LOADKX")

		-- Bad proto header & DUPCLOSURE capture bounds
		local okBadHdr, errBadHdr = verifyMod({
			version = Tags.LBC_VERSION_TARGET,
			mainid = 0,
			strings = {},
			protos = {
				{
					id = 0,
					maxstacksize = -1,
					numparams = 0,
					nups = 0,
					isvararg = false,
					flags = 0,
					linedefined = 1,
					code = { encodeAbc(Opcodes.LOP_RETURN, 0, 1, 0) },
					kTypes = {},
					kValues = {},
					p = {},
				},
			},
		})
		sert.eq(okBadHdr, false)
		expect(errBadHdr ~= nil, "expected malformed proto header")

		-- Profiles resolve invalid/default branch
		sert.eq(Ouro.Profiles.resolve("experimental").LuauSolverV2, true)
		sert.throws(function()
			Ouro.Profiles.resolve("unknown-profile" :: any)
		end, "profile")
		sert.throws(function()
			Ouro.Profiles.resolve(123 :: any)
		end, "profile")
	end)
end)

if not sert._bundled then
	return sert.run(sert.parseCliArgs(...))
end
return nil
