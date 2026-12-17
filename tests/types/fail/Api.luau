--!strict
local Ouro = require("../../..")

local badOptions: Ouro.ParseOptions = { lossless = "yes" } -- expect-error

local badCompile: Ouro.CompileOptions = { optimizationLevel = "high" } -- expect-error

local badConstant: Ouro.CompileConstant = { type = "number", value = "bad" } -- expect-error
local badLoadMode: Ouro.LoadMode = "bytecode" -- expect-error

local badEnvOpts: Ouro.EnvironmentOptions = { libraries = { 123 } } -- expect-error

local badLoadOpts: Ouro.LoadOptions = { timeout = "fast" } -- expect-error

local badCompileCall = Ouro.compile(123) -- expect-error
local badLoadCall = Ouro.load(123) -- expect-error
local badVmLoad: string = Ouro.VM.loadBytecode("x") -- expect-error
local badDeserialize: number = Ouro.Bytecode.deserialize("x") -- expect-error
local badVerify = Ouro.Bytecode.verify(123) -- expect-error
local badSerialize = Ouro.Bytecode.serialize(123) -- expect-error
local badVisitor: Ouro.AstVisitor = { enter = "bad" } -- expect-error
local badLimits: Ouro.ResourceLimits = { maxStringLength = "10" } -- expect-error
local badPreset: Ouro.SandboxPreset = "unsafe" -- expect-error
local badSandboxOpts: Ouro.SandboxOptions = { preset = "invalid" } -- expect-error
local badRunOpts: Ouro.RunOptions = { mode = "invalid" } -- expect-error
local badDisasm: string = Ouro.Bytecode.disassemble("x") -- expect-error

local result: Ouro.ParseResult = Ouro.parse("return 1")
local badStatus: "unknownStatus" = result.status -- expect-error
local badRange: string = result:kind(result.root) -- expect-error
local badText: number = result:text(result.root) -- expect-error
local badProfile: Ouro.ProfileName = "invalid" -- expect-error
local badErrKind: Ouro.ErrorKind = "bogus" -- expect-error
local badEvalCall = Ouro.eval(123) -- expect-error
local badDisOpts: Ouro.DisassembleOptions = { flags = "bad" } -- expect-error
local badAstCall = Ouro.Ast.toTables(123) -- expect-error
local badPrintInput = Ouro.Ast.print(123) -- expect-error
local badPrintOpts: Ouro.PrintOptions = { compact = "yes" } -- expect-error
local compileRes: Ouro.CompileResult = Ouro.compileResult("return 1")
local badCompileBytecode: string = compileRes.bytecode -- expect-error
local sb: Ouro.Sandbox = Ouro.sandbox()
local badSbRunOpts = sb:run("return 1", 123) -- expect-error
local badSbRunField = sb:run("return 1", { timeout = "bad" }) -- expect-error
local badSbEvalField = sb:eval("1 + 1", { mode = "invalid" }) -- expect-error
local badKind = Ouro.Kinds.DoesNotExist -- expect-error
local badToken = Ouro.Tokens.DoesNotExist -- expect-error
local badVmHelper = Ouro.VM.getUpvalues("not_fn") -- expect-error
local badVmReset = Ouro.VM.resetBudget(123) -- expect-error
local dummyFn: (...any) -> ...any = function() end
local badCloneNonNil: (...any) -> ...any = Ouro.VM.cloneFunction(dummyFn) -- expect-error
local badTraceback = Ouro.VM.traceback({}) -- expect-error
local badFlagRead = Ouro.Compiler.CompilerFlags.UnknownCompilerFlag -- expect-error
local badFlagVal: Ouro.CompilerFlags = { LuauOptimizeExportTable = 123 } -- expect-error
local badFlagType: Ouro.CompileOptions = { flags = { LuauCompileInlineDepth = "deep" } } -- expect-error
local badGrammarRead = Ouro.Profiles.named.studio.UnknownGrammarFlag -- expect-error
local badGrammarVal: Ouro.GrammarFlags = { LuauSolverV2 = "yes" } -- expect-error
local badEvalBinary = Ouro.eval("1", { mode = "binary" }) -- expect-error
local badSbEvalBinary = sb:eval("1", { mode = "binary" }) -- expect-error
local function dummyDecoder(op: number)
	return op
end
local badEvalDecoder = Ouro.eval("1", { decoder = dummyDecoder }) -- expect-error
local badSbEvalDecoder = sb:eval("1", { decoder = dummyDecoder }) -- expect-error
local badSetUpv = Ouro.VM.setUpvalue("not_fn", 1, 2) -- expect-error
local badGetCov = Ouro.VM.getCoverage(123) -- expect-error
local badLoadProto = Ouro.VM.loadProto("not_proto") -- expect-error
local badCreateEnv = Ouro.VM.createEnvironment({ readOnly = "yes" }) -- expect-error
local badForkEnv = Ouro.VM.forkEnvironment(123) -- expect-error
local badEncoderTable: Ouro.BytecodeEncoder = { encode = "not_a_fn" } -- expect-error
local badDecoderTable: Ouro.BytecodeDecoder = { decode = 123 } -- expect-error
local badEncoderMissing: Ouro.BytecodeEncoder = { decode = function(_self: any, _code: { number }) end } -- expect-error
local badDecoderMissing: Ouro.BytecodeDecoder = { encode = function(_self: any, _code: { number }) end } -- expect-error
local badTokName: string = Ouro.Tokens.names[61] -- expect-error
local badLoadBcText = Ouro.VM.loadBytecode("x", { mode = "text" }) -- expect-error
local badLoadBcCompile = Ouro.VM.loadBytecode("x", { compile = { optimizationLevel = 2 } }) -- expect-error
local protoModForFail: Ouro.ProtoModule = assert(Ouro.Compiler.compileProto("return 1"))
local badLoadProtoText = Ouro.VM.loadProto(protoModForFail, { mode = "text" }) -- expect-error
local badLoadProtoCompile = Ouro.VM.loadProto(protoModForFail, { compile = { optimizationLevel = 2 } }) -- expect-error
local badLoadProtoDecoder = Ouro.VM.loadProto(protoModForFail, { decoder = dummyDecoder }) -- expect-error
local badCompileProtoEnc = Ouro.Compiler.compileProto("return 1", { encoder = dummyDecoder }) -- expect-error

return {
	badOptions = badOptions,
	badCompile = badCompile,
	badConstant = badConstant,
	badLoadMode = badLoadMode,
	badEnvOpts = badEnvOpts,
	badLoadOpts = badLoadOpts,
	badCompileCall = badCompileCall,
	badLoadCall = badLoadCall,
	badVmLoad = badVmLoad,
	badDeserialize = badDeserialize,
	badVerify = badVerify,
	badSerialize = badSerialize,
	badVisitor = badVisitor,
	badLimits = badLimits,
	badPreset = badPreset,
	badSandboxOpts = badSandboxOpts,
	badRunOpts = badRunOpts,
	badDisasm = badDisasm,
	badStatus = badStatus,
	badRange = badRange,
	badText = badText,
	badProfile = badProfile,
	badErrKind = badErrKind,
	badEvalCall = badEvalCall,
	badDisOpts = badDisOpts,
	badAstCall = badAstCall,
	badPrintInput = badPrintInput,
	badPrintOpts = badPrintOpts,
	badCompileBytecode = badCompileBytecode,
	badSbRunOpts = badSbRunOpts,
	badSbRunField = badSbRunField,
	badSbEvalField = badSbEvalField,
	badKind = badKind,
	badToken = badToken,
	badVmHelper = badVmHelper,
	badVmReset = badVmReset,
	badCloneNonNil = badCloneNonNil,
	badTraceback = badTraceback,
	badFlagRead = badFlagRead,
	badFlagVal = badFlagVal,
	badFlagType = badFlagType,
	badGrammarRead = badGrammarRead,
	badGrammarVal = badGrammarVal,
	badEvalBinary = badEvalBinary,
	badSbEvalBinary = badSbEvalBinary,
	badEvalDecoder = badEvalDecoder,
	badSbEvalDecoder = badSbEvalDecoder,
	badSetUpv = badSetUpv,
	badGetCov = badGetCov,
	badLoadProto = badLoadProto,
	badCreateEnv = badCreateEnv,
	badForkEnv = badForkEnv,
	badEncoderTable = badEncoderTable,
	badDecoderTable = badDecoderTable,
	badEncoderMissing = badEncoderMissing,
	badDecoderMissing = badDecoderMissing,
	badTokName = badTokName,
	badLoadBcText = badLoadBcText,
	badLoadBcCompile = badLoadBcCompile,
	badLoadProtoText = badLoadProtoText,
	badLoadProtoCompile = badLoadProtoCompile,
	badLoadProtoDecoder = badLoadProtoDecoder,
	badCompileProtoEnc = badCompileProtoEnc,
}
