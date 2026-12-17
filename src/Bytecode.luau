--!strict
--[[
Bytecode codec, static verifier, disassembler, opcode tables, and instruction helpers for Luau `v3`–`v14` and `v100` bytecode (`Ouro.Bytecode`).

```luau
local Ouro = require("./ouro")

local bytecode = assert(Ouro.compile("return 20 + 22"))
assert(Ouro.Bytecode.verify(bytecode))
local listing = assert(Ouro.Bytecode.disassemble(bytecode))
assert(string.find(listing, "RETURN", 1, true) ~= nil)
```

[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly)
]]

local BytecodeBuilder = require("./Internal/BytecodeBuilder")
local BytecodeCodec = require("./Internal/BytecodeCodec")
local BytecodeDefs = require("./Internal/BytecodeDefs")
local BytecodeDisassembler = require("./Internal/BytecodeDisassembler")
local CallerError = require("./Internal/CallerError")
local Types = require("./Types")
CallerError.registerSource()

--- @ignore
type BytecodeDecoder = Types.BytecodeDecoder
--- @ignore
type ProtoModule = Types.ProtoModule
--- @ignore
type VerifierModule = typeof(require("./VM/Internal/Verifier"))

local cachedVerifier: VerifierModule? = nil

local Bytecode = {
	--[[ Map of upstream `LOP_*` instruction names to numeric opcodes. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	Opcodes = BytecodeDefs.Opcodes,
	--[[ Reverse lookup table mapping numeric opcodes to instruction names without the `LOP_` prefix. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	opcodeNames = BytecodeDefs.opcodeNames,
	--[[ Instruction word length (`1` or `2` 32-bit words) keyed by numeric opcode. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	opLengths = BytecodeDefs.opLengths,
	--[[ Map of upstream `LBF_*` fastcall builtin names to numeric builtin IDs. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	Builtins = BytecodeDefs.Builtins,
	--[[ Reverse lookup table mapping numeric builtin IDs to upstream `LBF_*` names. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	builtinNames = BytecodeDefs.builtinNames,
	--[[ Bytecode format version limits and constant/type tag constants (`LBC_*`). [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	Tags = BytecodeDefs.Tags,
	--[[ Encoded bytecode type tags (`LBC_TYPE_*`) returned by `CompileOptions.libraryMemberTypeCb`. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	Types = BytecodeDefs.Types,
	--[[ Upvalue capture mode tags (`LCT_*`) emitted by `LOP_CAPTURE`. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	Captures = BytecodeDefs.Captures,
	--[[ Function prototype flag bitmasks (`LPF_*`) stored on `Proto.flags`. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	ProtoFlags = BytecodeDefs.ProtoFlags,
	--[[ Inline feedback entry type tags (`LFT_*`). [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	FeedbackTypes = BytecodeDefs.FeedbackTypes,
	--[[ Bitmask flags controlling `Bytecode.disassemble` and `CompileOptions.dumpFlags` output. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	DumpFlags = BytecodeBuilder.DumpFlags,
	--[[
	Disassembles binary Luau bytecode or a `ProtoModule` into human-readable listings, returning `(listing, nil)` or `(nil, err)`.
	Accepts `(input, options?)` (`{ flags?, source?, decoder? }`).
	Throws a caller-framed error if any argument or option key is invalid, or if `decoder` is provided for a `ProtoModule` input.

	```luau
	local Ouro = require("./ouro")

	local bytecode = assert(Ouro.compile("local a = 1; return a"))
	local listing = assert(Ouro.Bytecode.disassemble(bytecode))
	assert(#listing > 0)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly)
	]]
	disassemble = BytecodeDisassembler.disassemble,
	--[[
	Decodes binary Luau bytecode (`v3`–`v14` and `v100`) into an immutable `ProtoModule`, returning `(module, nil)` or `(nil, err)`.
	Throws a caller-framed error if `bytecode` is not a `string` or `buffer`, or if `decoder` is malformed.

	```luau
	local Ouro = require("./ouro")

	local bytecode = assert(Ouro.compile("return 42"))
	local mod = assert(Ouro.Bytecode.deserialize(bytecode))
	assert(#mod.protos >= 1)
	```

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly)
	]]
	deserialize = BytecodeCodec.deserialize,
	--[[
	Encodes a `ProtoModule` back into binary Luau bytecode with an optional `BytecodeEncoder`, returning `(bytecode, nil)` or `(nil, err)`.
	Throws a caller-framed error if `protoModule` is not a table or `encoder` is malformed.

	[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly)
	]]
	serialize = BytecodeCodec.serialize,
	--[[ Unpacks delta-encoded line numbers and per-proto baseline offsets for `proto`, returning `(lineInfo, absInfo)` or `(nil, nil)` when stripped. Throws a caller-framed error if `proto` is not a table, or errors if `proto.code` or line-info bounds are malformed. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	decodeLineInfo = BytecodeCodec.decodeLineInfo,
	--[[ Formats a compiler or parser error message as a status-zero binary bytecode payload (`"\0" .. message`). [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	encodeError = BytecodeCodec.encodeError,
	--[[ Extracts the error message from a status-zero `string` or `buffer` bytecode payload, returning `nil` for valid or empty bytecode. Throws a caller-framed error if `bytecode` is not a `string` or `buffer`. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	decodeError = BytecodeCodec.decodeError,
	--[[ Computes the Luau bytecode string hash for an identifier or string constant. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	getStringHash = BytecodeBuilder.getStringHash,
	--[[ Packs `1` to `3` string constant indices into a 32-bit `LOP_GETIMPORT` identifier. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	getImportId = BytecodeBuilder.getImportId,
	--[[ Unpacks a 32-bit `LOP_GETIMPORT` identifier into `(count, id0, id1, id2)`. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	decomposeImportId = BytecodeCodec.decomposeImportId,
	--[[ Extracts the opcode byte (`0..255`) from a 32-bit bytecode instruction word. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	insnOp = BytecodeCodec.insnOp,
	--[[ Extracts operand `A` (`8`-bit unsigned) from a 32-bit bytecode instruction word. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	insnA = BytecodeCodec.insnA,
	--[[ Extracts operand `B` (`8`-bit unsigned) from a 32-bit bytecode instruction word. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	insnB = BytecodeCodec.insnB,
	--[[ Extracts operand `C` (`8`-bit unsigned) from a 32-bit bytecode instruction word. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	insnC = BytecodeCodec.insnC,
	--[[ Extracts signed `16`-bit operand `D` from a 32-bit bytecode instruction word. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	insnD = BytecodeCodec.insnD,
	--[[ Extracts signed `24`-bit operand `E` from a 32-bit bytecode instruction word. [Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly) ]]
	insnE = BytecodeCodec.insnE,
}

--[[
Statically validates binary bytecode or a `ProtoModule` without instantiating a closure, returning `(true, nil)` or `(false, err)`.
Throws a caller-framed error if `input` or `decoder` is invalid, or if `decoder` is provided for a `ProtoModule` input.

```luau
local Ouro = require("./ouro")

local bytecode = assert(Ouro.compile("return 1 + 2"))
local ok, err = Ouro.Bytecode.verify(bytecode)
assert(ok and err == nil)
```

[Open Documentation](https://ouro.kohl.gg/guide/pipeline/compiling#bytecode-codec-and-disassembly)
]]
function Bytecode.verify(input: string | buffer | ProtoModule, decoder: BytecodeDecoder?): (boolean, string?)
	local verifier = cachedVerifier
	if verifier == nil then
		verifier = require("./VM/Internal/Verifier")
		cachedVerifier = verifier
	end
	return (verifier :: VerifierModule).verify(input, decoder)
end

return table.freeze(Bytecode)
