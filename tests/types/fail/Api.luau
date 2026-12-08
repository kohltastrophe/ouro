--!strict
local Ouro = require("../../../")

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
local compileRes: Ouro.CompileResult = Ouro.compileResult("return 1")
local badCompileBytecode: string = compileRes.bytecode -- expect-error
local sb: Ouro.Sandbox = Ouro.sandbox()
local badSbRunOpts = sb:run("return 1", 123) -- expect-error
local badSbRunField = sb:run("return 1", { timeout = "bad" }) -- expect-error
local badSbEvalField = sb:eval("1 + 1", { mode = "invalid" }) -- expect-error
local badKind = Ouro.Kinds.DoesNotExist -- expect-error
local badVmHelper = Ouro.VM.getUpvalues("not_fn") -- expect-error
local badVmReset = Ouro.VM.resetBudget(123) -- expect-error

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
	badCompileBytecode = badCompileBytecode,
	badSbRunOpts = badSbRunOpts,
	badSbRunField = badSbRunField,
	badSbEvalField = badSbEvalField,
	badKind = badKind,
	badVmHelper = badVmHelper,
	badVmReset = badVmReset,
}
