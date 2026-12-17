--!strict
local Ouro = require("../../")
local OuroSrc = require("../../src")
assert(Ouro == OuroSrc)

local options: Ouro.ParseOptions = {
	profile = "studio",
	lossless = true,
	captureComments = true,
	allowDeclarationSyntax = false,
	requireEOF = true,
	recursionLimit = 512,
	typeLengthLimit = 512,
	errorLimit = 50,
	checkpointInterval = 2048,
	checkpoint = function(byteOffset: number): boolean?
		return byteOffset >= 0
	end,
}

local versionStr: string = Ouro.version
local luauVer: string = Ouro.luauVersion
local revStr: string = Ouro.upstreamRevision
local flags: Ouro.GrammarFlags = {
	LuauExperimentalWhileLocalSyntax = true,
	LuauExperimentalIfLocalSyntax = false,
	LuauDeclarationFixCrashOnBadUnicode = true,
}

local result: Ouro.ParseResult = Ouro.parse("local x: number = 1", options)
local astTree: Ouro.AstTable? = Ouro.Ast.toTables(result)
local astTreeMethod: Ouro.AstTable? = result:toTables()
local printOpts: Ouro.PrintOptions = { indent = "\t", newline = "\n", compact = false }
local printedFromResult: string = Ouro.Ast.print(result, printOpts)
local printedFromMethod: string = result:print(printOpts)
local printedFromTree: string = if astTree ~= nil then Ouro.Ast.print(astTree, { compact = true }) else ""
assert(
	#printedFromResult > 0 and printedFromMethod == printedFromResult and #printedFromTree > 0 and astTreeMethod ~= nil
)
local topExpr: Ouro.ParseResult = Ouro.parseExpression("1 + 2", options)
local topType: Ouro.ParseResult = Ouro.parseType("number?", options)
local studioFlags: Ouro.ResolvedFlags = Ouro.Profiles.resolve("studio")
local status: "ok" | "syntaxError" | "limit" | "cancelled" = result.status
local diagnostics: { Ouro.Diagnostic } = result.diagnostics
local comments: { Ouro.Comment } = result.comments
local hotcomments: { Ouro.HotComment } = result.hotcomments
local root: Ouro.NodeId = result.root
local kind: number = result:kind(root)
local kindName: string = result:kindName(root)
local startOffset: number, finishOffset: number = result:range(root)
local rootText: string = result:text(root)
local childCount: number = result:childCount(root)
local firstChild: Ouro.NodeId = result:childAt(root, 1)
local visitedCount = 0
local visitor: Ouro.AstVisitor = {
	enter = function(_nodeId: Ouro.NodeId, _nodeKind: number, _depth: number): boolean?
		visitedCount += 1
		return true
	end,
}
result:visit(visitor)
local directChildCount = 0
result:forEachChild(root, function(_childId: Ouro.NodeId): boolean?
	directChildCount += 1
	return true
end)
local line: number, column: number = result:position(0)
local offset: number = result:offset(line, column)
local reconstructed: string = result:reconstruct()
local formattedAllDiags: string = result:formatDiagnostics()
local firstDiag: Ouro.Diagnostic? = diagnostics[1]
local formattedSingleDiag: string = if firstDiag ~= nil then result:formatDiagnostic(firstDiag) else ""
local firstComment: Ouro.Comment? = comments[1]
local firstHot: Ouro.HotComment? = hotcomments[1]

local arena: Ouro.Arena = result.arena
local firstNode: Ouro.Node = arena.nodes[root]
local arenaKind: number = arena:kind(root)
local arenaKindName: string = arena:kindName(root)
local listId: Ouro.ListId = firstNode.body or 0
local arenaListCount: number = arena:listCount(listId)
local arenaListFirst: any = arena:listAt(listId, 1)
local arenaListItems: { any } = arena:listItems(listId)
local firstBinding: Ouro.Binding? = arena.bindings[1]
local firstBindingId: Ouro.BindingId = if firstBinding ~= nil then 1 else 0
local firstSymbolId: Ouro.SymbolId = if firstBinding ~= nil then firstBinding.name else 0
local tape: Ouro.TokenTape? = result.tape
local resultProfile: Ouro.ProfileName | "custom" = result.profile
local context: Ouro.ParserContext = Ouro.newContext({ profile = flags })
local chunkResult: Ouro.ParseResult = context:parse("return 1")
local exprResult: Ouro.ParseResult = context:parseExpression("1 + 2")
local typeResult: Ouro.ParseResult = context:parseType("number")
local isBusy: boolean = context.busy
context:reset()
local blockTag: number = Ouro.Kinds.AstStatBlock
local nameToken: number = Ouro.Tokens.Name
assert(
	visitedCount > 0
		and directChildCount > 0
		and #versionStr > 0
		and #luauVer > 0
		and #revStr > 0
		and nameToken > 255
		and status == "ok"
		and astTree ~= nil
		and (astTree :: Ouro.AstTable).type == "AstStatBlock"
		and topExpr.status == "ok"
		and topType.status == "ok"
		and studioFlags.LuauSolverV2 == true
		and studioFlags.LuauNoInline == false
		and arenaKind == kind
		and arenaKindName == "AstStatBlock"
		and arenaListCount >= 1
		and arenaListFirst ~= nil
		and #arenaListItems == arenaListCount
		and firstBindingId == 1
		and firstSymbolId >= 1
		and tape ~= nil
		and resultProfile == "studio"
		and chunkResult.status == "ok"
		and exprResult.status == "ok"
		and typeResult.status == "ok"
		and finishOffset >= startOffset
		and firstDiag == nil
		and firstComment == nil
		and firstHot == nil,
	"expected ok parse results"
)

local constTag: Ouro.CompileConstant = { type = "number", value = 1 }
local compilerFlags: Ouro.CompilerFlags = {
	LuauOptimizeExportTable = true,
	LuauCompileInlineDepth = 3,
}
local encoderFn: Ouro.BytecodeEncoder = function(op: number): number
	return op
end
local encoderTbl: Ouro.BytecodeEncoder = {
	encode = function(_self: any, _code: { number }) end,
}
local decoderTbl: Ouro.BytecodeDecoder = {
	decode = function(_self: any, _code: { number }) end,
}
type StatefulCodec = {
	xorKey: number,
	calls: number,
	encode: (self: StatefulCodec, code: { number }) -> (),
	decode: (self: StatefulCodec, code: { number }) -> (),
}
local StatefulCodec = {}
StatefulCodec.__index = StatefulCodec
function StatefulCodec.new(xorKey: number): StatefulCodec
	return setmetatable({ xorKey = xorKey, calls = 0 }, StatefulCodec) :: any
end
function StatefulCodec.encode(self: StatefulCodec, code: { number })
	self.calls += 1
	for i = 1, #code do
		code[i] = bit32.bxor(code[i], self.xorKey)
	end
end
function StatefulCodec.decode(self: StatefulCodec, code: { number })
	self.calls += 1
	for i = 1, #code do
		code[i] = bit32.bxor(code[i], self.xorKey)
	end
end
local statefulCodec: StatefulCodec = StatefulCodec.new(0x5A)
local statefulEncoder: Ouro.BytecodeEncoder = statefulCodec
local statefulDecoder: Ouro.BytecodeDecoder = statefulCodec
local methodCodec = { xorKey = 0x25 }
function methodCodec:encode(code: { number })
	for i = 1, #code do
		code[i] = bit32.bxor(code[i], self.xorKey)
	end
end
function methodCodec:decode(code: { number })
	for i = 1, #code do
		code[i] = bit32.bxor(code[i], self.xorKey)
	end
end
local methodEncoder: Ouro.BytecodeEncoder = methodCodec
local methodDecoder: Ouro.BytecodeDecoder = methodCodec
local inlineStatefulEncoder: Ouro.BytecodeEncoder = {
	xorKey = 0x33,
	encode = function(self: { xorKey: number }, code: { number })
		for i = 1, #code do
			code[i] = bit32.bxor(code[i], self.xorKey)
		end
	end,
}
local inlineStatefulDecoder: Ouro.BytecodeDecoder = {
	xorKey = 0x33,
	decode = function(self: { xorKey: number }, code: { number })
		for i = 1, #code do
			code[i] = bit32.bxor(code[i], self.xorKey)
		end
	end,
}
local statefulBin = assert(Ouro.compile("return 21 + 21", { encoder = statefulEncoder }))
assert(Ouro.Bytecode.verify(statefulBin, statefulDecoder))
local statefulLoaded = assert(Ouro.load(statefulBin, { mode = "binary", decoder = statefulDecoder }))
assert(statefulLoaded() == 42 and statefulCodec.calls >= 3)
local inlineBin = assert(Ouro.compile("return 40 + 2", { encoder = inlineStatefulEncoder }))
local inlineLoaded = assert(Ouro.load(inlineBin, { mode = "binary", decoder = inlineStatefulDecoder }))
assert(inlineLoaded() == 42)
local methodBin = assert(Ouro.compile("return 20 + 22", { encoder = methodEncoder }))
local methodLoaded = assert(Ouro.load(methodBin, { mode = "binary", decoder = methodDecoder }))
assert(methodLoaded() == 42)
local compileOptions: Ouro.CompileOptions = {
	optimizationLevel = 2,
	debugLevel = 2,
	typeInfoLevel = 1,
	coverageLevel = 0,
	vectorLib = "vector",
	vectorCtor = "create",
	vectorType = "vector",
	mutableGlobals = { "customGlobal" },
	libraryMemberConstantCb = function(_lib: string, _member: string): Ouro.CompileConstant?
		return constTag
	end,
	flags = compilerFlags,
	parse = options,
	maxInstructions = 2_000_000,
	allowDirectives = false,
}
local inlineFlagParse: Ouro.ParseResult = Ouro.parse("return 1", { profile = { LuauNoInline = true } })
assert(inlineFlagParse.status == "ok")
local inlineDepthBc, inlineDepthErr = Ouro.compile("return 1", { flags = { LuauCompileInlineDepth = 3 } })
local inlineExportBc, inlineExportErr = Ouro.compile("return 1", { flags = { LuauOptimizeExportTable = true } })
assert(assert(inlineDepthBc, inlineDepthErr) ~= "" and assert(inlineExportBc, inlineExportErr) ~= "")
local _defaultInlineDepth: number = Ouro.Compiler.CompilerFlags.LuauCompileInlineDepth
local _encBc, _encErr = Ouro.compile("return 1", { encoder = encoderFn })
local _encTblBc, _encTblErr = Ouro.compile("return 1", { encoder = encoderTbl })
local _decTblMod, _decTblErr = Ouro.Bytecode.deserialize(assert(_encTblBc, _encTblErr), decoderTbl)
assert(assert(_encBc, _encErr) ~= "" and assert(_decTblMod, _decTblErr) ~= nil)
local maybeBytecode, compileErr = Ouro.compile("local x: number = 1 + 2; return x", compileOptions)
local bytecode = assert(maybeBytecode, compileErr)
local maybeFromAst, astCompileErr = Ouro.compile(result, compileOptions)
local bytecodeFromAst = assert(maybeFromAst, astCompileErr)
local compileRes: Ouro.CompileResult = Ouro.compileResult("return 40 + 2", compileOptions)
local compiledProtoMod, compiledProtoErr = Ouro.Compiler.compileProto(result, { optimizationLevel = 1 })
local builder: Ouro.BytecodeBuilder? = compileRes.builder
local errBc: string = Ouro.Bytecode.encodeError(":1: test error")
local decodedErr: string? = Ouro.Bytecode.decodeError(errBc)
local decodedBufErr: string? = Ouro.Bytecode.decodeError(buffer.fromstring(errBc))
local opNum: number = Ouro.Bytecode.insnOp(0x01020304)
local _opA: number = Ouro.Bytecode.insnA(0x01020304)
local _opB: number = Ouro.Bytecode.insnB(0x01020304)
local _opC: number = Ouro.Bytecode.insnC(0x01020304)
local _opD: number = Ouro.Bytecode.insnD(0x01020304)
local _opE: number = Ouro.Bytecode.insnE(0x01020304)
local _opName: string = Ouro.Bytecode.opcodeNames[Ouro.Bytecode.Opcodes.LOP_RETURN]
local _opLen: number = Ouro.Bytecode.opLengths[Ouro.Bytecode.Opcodes.LOP_RETURN]
local _builtinName: string = Ouro.Bytecode.builtinNames[Ouro.Bytecode.Builtins.LBF_MATH_ABS]
local _tagVer: number = Ouro.Bytecode.Tags.LBC_VERSION_MAX
local _typeNum: number = Ouro.Bytecode.Types.LBC_TYPE_NUMBER
local _capVal: number = Ouro.Bytecode.Captures.LCT_VAL
local _protoNative: number = Ouro.Bytecode.ProtoFlags.LPF_NATIVE_FUNCTION
local _fbCall: number = Ouro.Bytecode.FeedbackTypes.LFT_CALLTARGET
assert(
	decodedBufErr == ":1: test error"
		and _opA >= 0
		and _opB >= 0
		and _opC >= 0
		and _opD ~= nil
		and _opE ~= nil
		and _opName == "RETURN"
		and _opLen == 1
		and _builtinName == "LBF_MATH_ABS"
		and _tagVer >= 3
		and _typeNum >= 0
		and _capVal >= 0
		and _protoNative >= 0
		and _fbCall >= 0
)
local _protoTableConst: Ouro.ProtoTableConstant = { keys = { 1 }, constants = { 1 }, length = 1 }
local _protoClassConst: Ouro.ProtoClassConstant = {
	className = 1,
	numPrivateInstanceProps = 0,
	numPrivateStaticProps = 0,
	propertyNames = {},
	methodNames = {},
}
assert(_protoTableConst.length == 1 and _protoClassConst.className == 1)
local importId: number = Ouro.Bytecode.getImportId(1, 2)
local impCount: number, imp0: number = Ouro.Bytecode.decomposeImportId(importId)
local _hashVal: number = Ouro.Bytecode.getStringHash("math")
local _retOp: number = Ouro.Bytecode.Opcodes.LOP_RETURN
local _absBuiltin: number = Ouro.Bytecode.Builtins.LBF_MATH_ABS
local decoderFn: Ouro.BytecodeDecoder = function(op: number): number
	return op
end
local disasmTextOpt: string?, disasmErr: string? =
	Ouro.Bytecode.disassemble(bytecode, { flags = Ouro.Bytecode.DumpFlags.Code })
local disasmText: string = assert(disasmTextOpt, disasmErr)
local disasmDecoded: string =
	assert(Ouro.Bytecode.disassemble(bytecode, { flags = Ouro.Bytecode.DumpFlags.Code, decoder = decoderFn }))
assert(#disasmDecoded > 0)
local protoModule: Ouro.ProtoModule = assert(Ouro.Bytecode.deserialize(bytecode))
local verifyOk: boolean, verifyErr: string? = Ouro.Bytecode.verify(bytecode)
assert(verifyOk and verifyErr == nil)
local reserialized: string?, serializeErr: string? = Ouro.Bytecode.serialize(protoModule)
assert(reserialized ~= nil and serializeErr == nil)
local decodedProtoModule: Ouro.ProtoModule = assert(Ouro.Bytecode.deserialize(bytecode, decoderFn))
assert(decodedProtoModule.version == protoModule.version)
local mainProto: Ouro.Proto = protoModule.protos[protoModule.mainid + 1]
local _kTypes: { number } = mainProto.kTypes
local _kValues: { any } = mainProto.kValues
local _linfo, _absinfo = Ouro.Bytecode.decodeLineInfo(mainProto)
assert(#_kTypes >= 0 and #_kValues >= 0 and (_linfo == nil or #_linfo > 0))
local resLimits: Ouro.ResourceLimits = {
	maxStringLength = 4096,
	maxTableSize = 1024,
	maxBufferSize = 4096,
	maxPatternLength = 256,
	maxPatternSteps = 100_000,
	maxMemoryBytes = 16_777_216,
}
local defaultResLimits: Ouro.ResourceLimits? = Ouro.PRESETS.balanced.resourceLimits
local optOutLoadOpts: Ouro.LoadOptions = {
	instructionLimit = 1000,
	resourceLimits = false,
}
assert(defaultResLimits ~= nil and defaultResLimits.maxStringLength ~= nil and optOutLoadOpts.resourceLimits == false)
local envOpts: Ouro.EnvironmentOptions = {
	globals = { helper = 1 },
	inheritHost = false,
	libraries = { "base", "math", "string", "table", "buffer" },
	readOnly = true,
	resourceLimits = resLimits,
}
local sandboxEnv = Ouro.VM.forkEnvironment(Ouro.VM.createEnvironment(envOpts))
local presetName: Ouro.SandboxPreset = "balanced"
local presetCfg: Ouro.SandboxPresetConfig = Ouro.PRESETS[presetName]
local strictPresetCfg: Ouro.SandboxPresetConfig = Ouro.PRESETS.strict
local profName: Ouro.ProfileName = "studio"
local profFlags: Ouro.ResolvedFlags = Ouro.Profiles.named[profName]
local stdLibName: Ouro.StandardLibrary = "math"
local sandboxOpts: Ouro.SandboxOptions = {
	preset = presetName,
	globals = { answer = 40 },
	libraries = { "base", "math", "string", "table" },
	inheritHost = false,
	readOnly = false,
	instructionLimit = 50_000,
	callLimit = 64,
	timeout = 1,
	resourceLimits = resLimits,
	allowDirectives = false,
}
local sb: Ouro.Sandbox = Ouro.sandbox(sandboxOpts)
local sbRunOk: boolean, sbRunRes: any = sb:run("return answer + 2")
local sbEvalOk: boolean, sbEvalRes: any = sb:eval("answer + 2")
local sbLoadOpts: Ouro.SandboxLoadOptions = { name = "=sb_api", instructionLimit = false, interrupt = false }
local sbEvalOpts: Ouro.SandboxEvalOptions = { name = "=sb_eval_api", instructionLimit = false, onCall = false }
local sbRunArgsOk: boolean, sbRunArgsVal: any = sb:run("local a, b = ...; return a + b", sbLoadOpts, 1, 2)
local sbEvalArgsOk: boolean, sbEvalArgsVal: any = sb:eval("1 + ...", sbEvalOpts, 1)
local parsedChunk: Ouro.ChunkInput = result
local bufChunk: Ouro.ChunkInput = buffer.fromstring(bytecode)
local sbRunParsedOk: boolean = sb:run(parsedChunk, sbLoadOpts)
local sbRunBufOk: boolean, sbRunBufVal: any = sb:run(bufChunk, { mode = "binary" })
local sbLoadedFn, sbLoadErr = sb:load("return answer + 2", sbLoadOpts)
local sbBc, sbBcErr = sb:compile("return 1 + 1")
local sbFork: Ouro.Sandbox = sb:fork({ globals = { extra = 1 } })
sb:set("extra", 2)
local _sbGetVal: any = sb:get("extra")
sb:resetBudgets()
sb:resetEnv()
sb:reset()
local runOpts: Ouro.RunOptions = {
	preset = "strict",
	globals = { x = 21 },
	name = "=run_api",
}
local evalOpts: Ouro.EvalOptions = {
	preset = "strict",
	globals = { x = 21 },
	name = "=eval_api",
}
local runOk: boolean, runVal: any = Ouro.run("return x * 2", runOpts)
local evalOk: boolean, evalVal: any = Ouro.eval("x * 2", evalOpts)
local topLoadedFn, topLoadErr = Ouro.load("return 42")
assert(assert(topLoadedFn, topLoadErr)() == 42)
local errKind: Ouro.ErrorKind = Ouro.classifyError("instruction limit exceeded")
assert(
	Ouro.classifyError("Parse cancelled") == "cancelled"
		and Ouro.classifyError("Exceeded allowed recursion depth") == "syntax"
		and Ouro.classifyError("Reached error limit") == "syntax"
		and Ouro.classifyError("Out of local registers") == "compile"
		and Ouro.classifyError("Out of upvalue registers") == "compile"
		and Ouro.classifyError("Out of registers") == "compile"
		and Ouro.classifyError("Exceeded closure limit") == "compile"
		and Ouro.classifyError("Exceeded userdata type limit in the compilation options") == "compile"
)
local disOpts: Ouro.DisassembleOptions = { flags = Ouro.Bytecode.DumpFlags.Code }
local disOptOut, disOptErr = Ouro.Bytecode.disassemble(assert(compileRes.bytecode), disOpts)
local _formattedCompileDiags: string = compileRes:formatDiagnostics()
local errCompileRes: Ouro.CompileResult = Ouro.compileResult("local =")
local _formattedCompileDiag: string = if errCompileRes.diagnostics[1] ~= nil
	then errCompileRes:formatDiagnostic(errCompileRes.diagnostics[1])
	else ""
assert(#_formattedCompileDiag > 0)
if builder ~= nil then
	builder:setDumpSource("return 40 + 2")
	local _fnDump: string = builder:dumpFunction(0)
	local _allDump: string = builder:dumpEverything()
	local _remarks: string = builder:dumpSourceRemarks()
	local _tinfo: string = builder:dumpTypeInfo()
	assert(
		type(_fnDump) == "string"
			and type(_allDump) == "string"
			and type(_remarks) == "string"
			and type(_tinfo) == "string"
	)
end
assert(
	presetCfg.allowDirectives == false
		and strictPresetCfg.allowDirectives == false
		and profFlags.LuauSolverV2 == true
		and stdLibName == "math"
		and sbRunOk
		and sbRunRes == 42
		and sbEvalOk
		and sbEvalRes == 42
		and sbRunArgsOk
		and sbRunArgsVal == 3
		and sbEvalArgsOk
		and sbEvalArgsVal == 2
		and sbRunParsedOk
		and sbRunBufOk
		and sbRunBufVal == 3
		and assert(sbLoadedFn, sbLoadErr)() == 42
		and assert(sbBc, sbBcErr) ~= ""
		and sbFork.preset == "balanced"
		and runOk
		and runVal == 42
		and evalOk
		and evalVal == 42
		and errKind == "budget"
		and assert(disOptOut, disOptErr) ~= ""
		and rootText == "local x: number = 1"
		and formattedAllDiags == ""
		and formattedSingleDiag == ""
)
local decoderLoadOpts: Ouro.LoadOptions = {
	name = "=decoded",
	mode = "binary",
	env = sandboxEnv,
	decoder = decoderFn,
}
assert(decoderLoadOpts.decoder == decoderFn)
local loadMode: Ouro.LoadMode = "text"
local loadOptions: Ouro.LoadOptions = {
	name = "=api",
	env = sandboxEnv,
	compile = compileOptions,
	mode = loadMode,
	safeEnv = false,
	timeout = 5,
	instructionLimit = 10000,
	callLimit = 64,
	interruptInterval = 1024,
	interrupt = function(): boolean?
		return true
	end,
	getGlobal = function(k: string, envTable: { [any]: any }): any
		return rawget(envTable, k)
	end,
	setGlobal = function(k: string, val: any, envTable: { [any]: any })
		rawset(envTable, k, val)
	end,
	onCall = function(_info: Ouro.DebugFrameInfo) end,
	onReturn = function(_info: Ouro.DebugFrameInfo) end,
	onLine = function(_lineNum: number, _info: Ouro.DebugFrameInfo) end,
	onBreak = function(_lineNum: number, _info: Ouro.DebugFrameInfo) end,
	resourceLimits = resLimits,
}
local fn, loadErr = Ouro.load("local a = ...; return a + 1", loadOptions)
local checkedFn = assert(fn, loadErr)
local binLoadOpts: Ouro.BytecodeLoadOptions = { name = "=bin_api", env = sandboxEnv, mode = "binary" }
local binFn = assert(Ouro.VM.loadBytecode(bytecode, binLoadOpts))
local protoLoadOpts: Ouro.ProtoLoadOptions = { name = "=proto_api", mode = "auto" }
local protoFn = assert(Ouro.VM.loadProto(assert(compiledProtoMod, compiledProtoErr), protoLoadOpts))
local compileProtoOpts: Ouro.CompileProtoOptions = { optimizationLevel = 2, debugLevel = 1 }
local compiledProto2, compiledProtoErr2 = Ouro.Compiler.compileProto("return 42", compileProtoOpts)
local asciiTokName: string? = Ouro.Tokens.names[61]
local retTokName: string? = Ouro.Tokens.names[Ouro.Tokens.ReservedReturn]
assert(compiledProto2 ~= nil and compiledProtoErr2 == nil and asciiTokName == nil and retTokName == "ReservedReturn")
local covBc = assert(Ouro.compile("return 1", { coverageLevel = 1 }))
local covFn = assert(Ouro.VM.loadBytecode(covBc, { name = "=cov_api" }))
local covRes = covFn()
local resetOk: boolean = Ouro.VM.resetBudget(checkedFn)
local cov: { Ouro.CoverageEntry } = assert(Ouro.VM.getCoverage(covFn))
local upvFactory = assert(Ouro.load("local v = ...; return function() return v end", { name = "=upv_api" }))
local upvFn = upvFactory(7)
local upvs: { Ouro.UpvalueInfo } = assert(Ouro.VM.getUpvalues(upvFn))
local setUpvOk: boolean = Ouro.VM.setUpvalue(upvFn, 1, 9)
local clonedUpvFn = assert(Ouro.VM.cloneFunction(upvFn, { env = sandboxEnv, instructionLimit = 500 }))
assert(
	compileRes.status == "ok"
		and #bytecodeFromAst > 0
		and impCount == 2
		and imp0 == 1
		and #disasmText > 0
		and decodedErr == ":1: test error"
		and opNum == 4
		and (builder == nil or (#builder:getBytecode() > 0 and #builder:toProtoModule().protos > 0))
		and mainProto.maxstacksize >= 1
		and binFn() == 3
		and protoFn() == nil
		and covRes == 1
		and resetOk
		and #cov == 1
		and cov[1].totalHits == 1
		and #upvs == 1
		and setUpvOk
		and clonedUpvFn() == 9,
	"expected ok compile and load"
)
assert(checkedFn(41) == 42, "expected VM execution to return 42")
local traceEmpty: string = Ouro.VM.traceback()
local traceText: string = Ouro.VM.traceback("check")
local traceLevel: string = Ouro.VM.traceback("check", 2)
local traceCo: string = Ouro.VM.traceback(coroutine.running())
local traceCoFull: string = Ouro.VM.traceback(coroutine.running(), "check", 2)
assert(#traceEmpty >= 0 and #traceText > 0 and #traceLevel > 0 and #traceCo >= 0 and #traceCoFull > 0)

return {
	status = status,
	kind = kind,
	kindName = kindName,
	startOffset = startOffset,
	finishOffset = finishOffset,
	childCount = childCount,
	firstChild = firstChild,
	offset = offset,
	reconstructed = reconstructed,
	exprResult = exprResult,
	typeResult = typeResult,
	isBusy = isBusy,
	blockTag = blockTag,
	bytecode = bytecode,
	compileRes = compileRes,
	protoModule = protoModule,
	traceText = traceText,
}
