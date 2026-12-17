---
title: Implementation Contracts
description: Internal module invariants across the lexer, arena, parser, bytecode compiler, codec, and register VM.
outline: deep
sidebar_position: 2
---

# Implementation Contracts

Reference: Luau 0.750, commit `d87dca357ec377579c12e68651356f7d08fbedfb`.
Runtime modules use relative `require("./Module")`, and entrypoints use `@self`
to address child modules on both hosts. Require the root module (`local Ouro = require("./ouro")`). Public submodules (`Ast`, `Profiles`, `Tokens`, `Kinds`, `Compiler`, `Bytecode`, `VM`, `PRESETS`) load lazily on first access. Internal helpers (`Lexer`, `Arena`, `State`, `Parser`, `RuntimeParser`, `TypeParser`, `Declarations`, `BytecodeBuilder`, `BytecodeDisassembler`) stay decoupled from the root facade.
Keep a cloned Roblox package instance alive until needed submodules have loaded.
On standalone Luau, `VM` loads `Verifier`, `Direct` (`DirectBlocks`, `FrameRuntime`), `Threaded`, `ThreadedLower`, `ThreadedCold`, `Dispatch`, `DispatchGuarded`, `Fastcalls`, `PatternMatch`, `ResourceLimits`, and `Sandbox` lazily on first use.
On Roblox, requiring `Ouro.VM` preloads core VM execution submodules so destroying a cloned package after requiring `Ouro.VM` stays safe for precompiled bytecode, while `PatternMatch`, `ResourceLimits`, and `Sandbox` still load lazily on first use.
Source is portable `--!strict` Luau passing both old and new solvers.

## Lexer (`Internal/Lexer.luau`)

`Lexer.new(source, options)` returns a private mutable context. `:next()` sets
`kind, start, finish, value, symbol, error` and returns the numeric kind. Initial
kind is EOF, and callers invoke `:next()` once to prime the stream. Spans are zero-based exclusive byte offsets.
`value` is the identifier string, numeric value (`nil` if malformed), or decoded string
(`nil` if invalid). `symbol` is the identifier's result-local symbol ID (`0` for punctuation).
`:lookahead()` returns `(kind, value)` without mutating public current-token fields.
The lexer never allocates transient token tables. Symbols are stored in `symbols` and `symbolMap`.
`lineStarts = { 0, ... }` tracks line offsets where each LF starts a new line.
`comments` records `{ kind, start, finish }`, and `hotcomments` records `{ header, content, start, finish }`.
When `options.lossless` is enabled, `tape` stores dense parallel arrays `kinds, starts, finishes, count`
covering the entire source (including whitespace and comments, excluding zero-width EOF), with `Tokens.Unparsed` for any fatal tail. Single-character ASCII tokens record their raw `string.byte` code `1..127` (`< Tokens.Char_END`), while unexpected non-ASCII bytes `128..255` outside strings and comments emit `Tokens.BrokenUnicode` (`288`).
`options.checkpoint` is invoked at bounded work intervals (including inside long lexical tokens) and may return `false` to cancel via `{ parserSignal = "cancelled" }`.
There is no module-global mutable parser state.

## Arena (`Internal/Arena.luau`)

`Arena.new(symbols?, sourceBytes?, symbolMap?)` creates a result-local arena. Public `Arena` types expose read-only tables and inspection methods (`kind(id) -> number`, `kindName(id) -> string`, `listCount`, `listAt`, `listItems`), while internal parser and compiler helpers also use `listHasProp` and construct nodes via `:add(nodeRecord) -> NodeId` (with numeric `nodeRecord.kind` tags from `Arena.Kinds`) and `:list(values) -> ListId`.
Fields: `nodes`, parallel SoA arrays `kinds`, `starts`, and `finishes`, module flags `hasTypeAnnotations` and `hasClasses`, parallel `listFirsts` and `listCounts`, `listValues`, `bindings`, and `symbols`.
A `NodeId`, `ListId`, or `BindingId` of `0` means absent.
Binding records store `name = symbolId`, `start`, `finish`, `annotation = NodeId`, `shadow = BindingId`, `functionDepth`, `loopDepth`, `scopeDepth`, `isConst`, and `isExported`.
Every parse result owns its arena, and published nodes and lists are never reused.

## State (`Internal/State.luau`)

`State.new(lexer, arena, options, scratch?)` primes the lexer and initializes parser state (or `:reset(...)` when recycling a `ParserContext` scratch `State`).
Fields `kind, start, finish, value, symbol` mirror the current token alongside `previousStart` and `previousFinish`.
Methods: `:advance()`, `:peek() -> (kind, value)`, `:isName(text)`, `:consume(kind) -> boolean`,
`:expect(kind, context?)`, `:expectClose(expected, opener, begin, search?, endMatch?)`,
`:expectName(context?) -> (symbol, start, finish)`, `:symbolFor(text) -> SymbolId`,
`:report(start, finish, message, code?)`, `:node(record) -> NodeId`, `:list(values) -> ListId`,
`:mark() -> number`, `:restore(mark)`, `:bind(symbol, start, finish, annotation?, isConst?) -> BindingId`,
`:lookup(symbol) -> BindingId`, and `:enter(context?)` for recursion depth checks.
State fields include `source, arena, diagnostics, options, profile, functionDepth, loopDepth, blockDepth, vararg`.
`:report` suppresses duplicate locations and enforces the error limit via a structured signal.
`options.profile` resolves to an immutable feature flag table.

`Parser.luau` injects `state.parseType`, `state.parseTypePack`,
`state.parseGenerics`, `state.parseTypeStatement`, and `state.parseTypeParams` from `TypeParser.luau`, plus
`state.parseDeclaration` and `state.parseClass` from `Declarations.luau`.
It also injects `state.parseExpression`, `state.parseFunction`,
and `state.parseAttributes` from `RuntimeParser.luau`.

## `Internal/RuntimeParser.luau`

Exports `parseChunk(state) -> NodeId`, `expression(state, limit?) -> NodeId`,
`block(state, stopTokens?, scoped?) -> NodeId`,
`functionBody(state, start, isMethod?, passedGenerics?, attrs?, debugname?, localName?, keywordFinish?) -> (NodeId, BindingId)`,
`attributes(state) -> ListId`, and `parseClassReference(state) -> NodeId`.
Type statements and declarations dispatch to the injected callbacks on `state`.
Statement lists are stored as arena `ListId` values while preserving lexical scope, source spans, error recovery nodes, and semantic parser checks.

## Profiles (`Profiles.luau`)

`Profiles.resolve(nameOrTable?)` resolves named profiles (`upstream` for official C++ bool defaults,
`studio` for conservative shipping Studio grammar, and `experimental` with all ported grammar flags enabled) or validates and freezes a custom `GrammarFlags` table.
Pass `options.allowDeclarationSyntax = true` to enable `.d.luau` definition parsing.

## `Internal/Parser.luau` / Result

Exports `parse`, `parseExpression`, `parseType`, and `newContext`. Non-string sources and unknown `ParseOptions` keys (including internal lexer flags or compiler flags) throw validation errors. `ParserContext:reset()` swaps fresh scratch tables and advances an active generation counter so abandoned yielded coroutines cannot corrupt subsequent parses.
`ParseResult` contains `status, root, arena, source, diagnostics, lineStarts, comments, hotcomments, tape, profile, flags`.
`status` is `"ok" | "syntaxError" | "limit" | "cancelled"`, with `root = 0` when unavailable.
Results provide `kind`, `kindName`, `range`, `text`, `position`, `offset`, `formatDiagnostic`, `formatDiagnostics`, `childCount`, `childAt`, `forEachChild`, `visit`, `reconstruct`, `toTables`, and `print` methods. `forEachChild` and `visit` traverse schema-ordered children without allocating per-node tables and throw on invalid callbacks, `AstVisitor` keys, or non-numeric node IDs.
`Ast.toTables(result)` throws on invalid inputs and returns `AstTable?` (`nil` when `root == 0`), emitting lossless upstream-named tables (`type`, numeric `start`/`finish`, all parsed metadata, and `false` for absent unnamed entries). `Ast.print(input, options?)` (lazy-loading `Internal/AstPrinter.luau`) prints any non-error `AstTable` or `ParseResult` back into valid Luau source with optional `indent`, `newline`, and `compact` formatting. It throws caller-framed errors on invalid inputs, metatable or unknown options, invalid identifiers, cyclic graphs, excessive nesting depth, `root == 0`, or `Ast*Error` nodes.
Diagnostics are `{ start, finish, message, code }`.

## Bytecode (`BytecodeDefs`, `BytecodeBuilder`, `BytecodeCodec`, `BytecodeDisassembler`)

`Internal/BytecodeDefs.luau` is generated from official `Bytecode.h` and `Compiler.cpp` by `tools/generate.py` (excluding experimental `BytecodeGraph.cpp` and `Sccp.cpp`).
It exports `Opcodes`, `opcodeNames`, `opLengths`, `isJumpD`, `isFastCall`, `isSkipC`,
`Tags`, `Types`, `Builtins`, `Captures`, `ProtoFlags`,
`FeedbackTypes`, `builtinNames`, and `CompilerFlags`.
`Internal/BytecodeBuilder.luau` constructs and serializes Luau bytecode (`v14` by default, `v100` for classes) including string tables, constant pools, protos, debug info, and typeinfo. It exposes `new`, `newTableShape`, `ConstantType`, `kMaxConstantCount`, `kMaxClosureCount`, `kMaxTableShapeLength`, `getStringHash`, `getImportId`, and `DumpFlags` (`Code`, `Lines`, `Source`, `Locals`, `Remarks`, `Types`, `Constants`).
`Internal/BytecodeDisassembler.luau` exports standalone `disassemble(input, options?) -> (string?, string?)` alongside builder dump helpers for disassembly, source remarks, and typeinfo. It throws on invalid caller arguments (including metatable options, unknown keys, negative `flags`, or passing `decoder` with a `ProtoModule`). Corrupt bytecode and malformed or metatable-tainted `ProtoModule` tables (including out-of-range `nups`) return `(nil, err)`.
`Internal/BytecodeCodec.luau` exports instruction decoders (`insnOp`, `insnA`, `insnB`, `insnC`, `insnD`, `insnE`), `decomposeImportId`, `encodeError` (requires string), `decodeError`, `decodeLineInfo(proto)` (requires table), `serialize(protoModule, encoder?) -> (string?, string?)`, and `deserialize(data, decoder?) -> (ProtoModule?, string?)`. Deserialization produces flat `kTypes`/`kValues` constants and compact `lineData`/`linegaplog2`. It validates constant references, child protos, debug indices, userdata indices, v11+/v12+ feedback/proto bounds, metatable cleanliness on `ProtoModule` tables, and EOF bounds. `deserialize` and `serialize` preserve per-proto `feedback` vectors and `costModelLo`/`costModelHi` metadata when present (encoding `cost = 0` and an empty feedback vector when omitted). `Ouro.Bytecode.verify(input, decoder?)` delegates to `VM/Internal/Verifier.verify` and throws on invalid `decoder` arguments or when `decoder` is passed with a `ProtoModule`.

## Compiler (`Compiler.luau` & Internal Helper Modules)

Top-level `Ouro.compile(sourceOrParseResult, compileOpts?) -> (string?, string?)` and
`Ouro.compileResult(sourceOrParseResult, compileOpts?)` alongside low-level
`Ouro.Compiler.compileProto(sourceOrParseResult, compileOpts?) -> (ProtoModule?, string?)` lower parsed arenas to
Luau bytecode across optimization levels `0`, `1`, and `2`, matching official `Luau.Compiler`. Compiling an existing `ParseResult` leaves `parseResult.arena` and `lineStarts` unmodified, preserving frozen and shared parse results. `Compiler.CompilerFlags` matches official Luau `0.750` defaults (`LuauCompileConstantRecordFix`, `LuauCompileTableFoldConditionLocals`, `LuauCompileConstantModelIife`, and `LuauBufferVectorFastcalls` default `false`) and omits dead upstream flags. `CompileOptions.maxInstructions` defaults to `2,000,000`, and `CompileOptions.allowDirectives` defaults to `true` in low-level `compile`/`load` (explicitly `false` in `"strict"` and `"balanced"` sandboxes, ignoring `--!optimize`, `--!native`, and `@native` directives completely). Unknown `CompileOptions` keys, invalid option types/ranges, invalid compiler flag keys/values, and non-string/non-`ParseResult` inputs throw validation errors.
Forward `ParseOptions` via `compileOpts.parse` and custom binary opcode encoding via `compileOpts.encoder` (`compileProto` rejects `encoder` because `ProtoModule` IR always uses unencoded canonical opcodes).
Seven internal helper modules under `src/Internal/` keep compiler responsibilities separate:
- `CompilerBuiltinFolding.luau` folds compile-time builtin calls and math constants.
- `CompilerBuiltins.luau` tracks mutable globals and resolves builtin fastcalls (`CompilerTypes` and `CompilerFolding` preserve `GlobalState.Default` per-global mutability checks, and `libraryMemberTypeCb` values must be integers in `0..255`).
- `CompilerClass.luau` emits class descriptors and lowers private field access.
- `CompilerExpr.luau` lowers expressions, locals, calls, and tables, enforcing exact `kMaxUpvalueCount` bounds.
- `CompilerFolding.luau` evaluates compile-time constants (`Constant`) and truthiness, cleaning scratch state via `pcall` if callbacks error.
- `CompilerInline.luau` models inlining cost and argument bindings, matching upstream Luau 0.750 loop-unroll folding and change-stack semantics inside `compileUnrolledFor`.
- `CompilerTypes.luau` encodes type info (`LBC_TYPE_*`), lowers vector constructors, and specializes typed locals using `@native` helpers, skipping annotation work when `typeInfoLevel == 0` and `arena.hasTypeAnnotations` is `false` and releasing scratch buffers on callback errors.

## VM (`VM/init.luau` & `VM/Internal/*`)

High-level execution entrypoints live on the root `Ouro` facade (`Ouro.run`, `Ouro.eval`, `Ouro.sandbox`, `Ouro.load`, `Ouro.PRESETS`, `Ouro.classifyError`), while `Ouro.VM` stays strictly low-level (`loadBytecode`, `loadProto`, `createEnvironment(options?)`, `forkEnvironment(baseEnv?, overrides?)`, `cloneFunction(fn, options?)`, `traceback(thread?, message?, level?)`, `getCoverage`, `getUpvalues`, `setUpvalue`, `resetBudget(fn)`). The VM executes Luau bytecode (`v3` through `v14`) in pure Luau and returns an error tuple for experimental class bytecode (`v100`).
`VM/Internal/Sandbox.luau` implements `Ouro.run`, `Ouro.eval`, and the reusable `Sandbox` handle (`:run`, `:eval`, `:load`, `:compile`, `:fork`, `:reset`, `:resetBudgets`, `:resetEnv`, `:get`, `:set`) over explicit frozen `PRESETS` (`strict`, `balanced`, `trusted`). `Sandbox` metatables are locked and frozen, private state is stored in a weak-keyed table, and public properties are read-only. `Ouro.load`, `Ouro.run`, `Sandbox:load`, and `Sandbox:run` accept `string | buffer | ProtoModule | ParseResult`. Validation runs eagerly on `CompileOptions` (including compiler `flags` keys) and `libraries`, routing argument errors to the caller frame. `:fork()` inherits `:set` globals without exposing guest writes, enforces explicit `allowDirectives` precedence, allows `false` to clear inherited hooks, and clones read-only environments with fresh isolated `PCG32` RNG state. Active `ModuleContext` instances are tracked in a weak-key table across `:load()` and `:run()` so `:resetBudgets()` resets surviving budgets, `:resetEnv()` clears guest globals and reseeds RNG, and `:reset()` performs both.
Low-level `Ouro.load` stays uncoupled: when `options.env` is omitted, it creates a fresh isolated `VM.createEnvironment()` without implicitly enabling preset resource limits or rewriting compiler flags. Unnamed text chunks format debug names from source (`[string "..."]`), while binary bytecode and `ProtoModule` inputs default to `"=chunk"`. Invalid chunk types, unknown option keys, bad option types/ranges, and contradictory `mode`/`decoder`/`compile` combinations throw validation errors.
`VM/Internal/Verifier.luau` validates proto headers (including metatable cleanliness and `upvalues`), operand/constant types, `LOP_FASTPCALL` targets, `LOP_NEWTABLE` hash size bounds, jump targets, capture trailers, and child-proto bounds before instantiation via a single-byte `OP_VERIFY_META` dispatch table and reusable scratch buffers. It freezes shared template tables, rejects `v100` classes regardless of binary vs `ProtoModule` origin, and pre-seeds `DUPTABLE` templates with power-of-2 hash seeds (`1..256` via `cloneDuptableSeed`). `VM/Internal/Loader.luau` caches templates only on deeply frozen `ProtoModule` inputs and snapshots mutable protos (`code`, constants, tables) on load.
`VM/Internal/RuntimeEnv.luau` builds isolated environments, manages pooled call frames and synthetic C frames, and tracks active guest call counts per coroutine via weak-key `activeThreads` (unwinding dead threads automatically). It computes `O(min(|env|, 12))` per-root `safeRootsMask` fast paths, increments `policyEpoch` on environment or host-wrapper taint changes, and caches frozen `ResourceLimits` wrappers and fork metatables. It formats guest stack traces (rejecting `NaN` levels in `debug.traceback`) and provides `collectgarbage("count" | "collect")`. Guest environments lock `getmetatable("")` to `"The metatable is locked"`. Writable and forked environments lock their own metatables (`__metatable = "locked"`), whereas `readOnly` returns a flat frozen table (`inheritHost = false`) or a locked proxy (`inheritHost = true`). Each environment, `cloneReadOnlyEnv`, and `VM.forkEnvironment` overlay receives a lazily seeded isolated 64-bit PCG32 `math.random` / `math.randomseed` state. `getfenv`, `setfenv`, `debug.info`, and `debug.traceback` enforce cross-sandbox isolation across live and dead foreign coroutines.
`VM/Internal/ResourceLimits.luau` (lazy-required when `ResourceLimits` are active) builds the opt-in stdlib wrappers for `maxStringLength`, `maxTableSize`, `maxBufferSize`, `maxPatternLength`, `maxPatternSteps`, and `maxMemoryBytes`. Pre-allocation bounds cover stdlib calls (`string.*`, `table.*`, `buffer.*`, `utf8.*`, `os.date`, `newproxy`), `rawget`, `next`, `table.unpack`, `table.remove`, `table.sort`, `xpcall`, `coroutine.create`/`wrap`/`resume`, and `stepImportChain`.
`VM/Internal/PatternMatch.luau` (lazy-required when `ResourceLimits` are active) implements a step-budgeted Luau `0.750` pattern matcher (`string.find`, `match`, `gmatch`, `gsub`) enforcing `maxPatternLength`, `maxPatternSteps`, streaming output `maxStringLength`, and cumulative `maxMemoryBytes`, while registering its chunk prefix so internal paths never leak into guest errors.
`VM/Internal/Fastcalls.luau` executes built-in fastcalls (`LBF_GETMETATABLE` respects the locked string metatable; `LBF_RAWGET` wraps returned functions and respects `ResourceLimits`) and invalidates `safeRootsMask` when raw built-ins mutate the active environment.
`VM/Internal/Direct.luau` and `VM/Internal/DirectBlocks.luau` implement the Tier-1 `@native` direct host-frame register VM for clean, unbounded, unhooked modules, using pooled register files, arity-specialized closure factories, general host loop drivers, and general straight-line basic-block pair/triple fusion. Dynamic `policyEpoch` checks deoptimize to Tier-2 on runtime environment or taint mutations.
`VM/Internal/Threaded.luau`, `VM/Internal/ThreadedLower.luau`, and `VM/Internal/ThreadedCold.luau` implement the Tier-2 `@native` block-threaded closure VM for guarded, hooked, and coverage modules. `Threaded.luau` manages pooled flat frames, unboxed immutable upvalues, arity-specialized calls, `onCall`/`onReturn` hooks, `LOP_COVERAGE` hit counting, and `policyEpoch` deoptimization caches keyed by `(ctx.policyEpoch, meta.env)`. `ThreadedLower.luau` lowers predecoded protos into closure operations with chunked instruction budgets and exact single-op `opsByPc` bailouts, and `ThreadedCold.luau` handles cold opcodes, `xpcall`, and `cloneFunction`.
`VM/Internal/Dispatch.luau` and `VM/Internal/DispatchGuarded.luau` provide the Tier-3 `@native` bytecode fallback (`Dispatch.runLoop`), entered lazily only when `shouldUseBytecode(ctx)` is true (`onLine` or `onBreak`). Both engines reuse persistent per-depth `frame.stack` tables and maintain open/closed upvalues, varargs, fast iterator prep, and `DUPTABLE` templates. They enforce exact `callLimit` (`activeCalls > callLimit`) and default recursion/stack caps (`LUAI_MAXCALLS = 20,000` frames and `1,000,000` active stack slots). `timeout` clocks start lazily on first call (`VM.resetBudget` clears `startClock`), and same-context `pcall`, `xpcall`, and `coroutine.resume` cannot swallow `instructionLimit`, `timeout`, `interrupt`, or `maxMemoryBytes` aborts (without duplicate `onCall` firing after recovery). Environment mutations and host-wrapper taint increment `policyEpoch` to deoptimize compiled protos cleanly. Host call return values, custom `for-in` iterators, and `__iter` metamethods wrap extracted host functions and tables through `wrapExtractedValue`. Global hooks intercept `setGlobal` across `SETGLOBAL`, `SETTABLE`, and `SETTABLEKS`, and `getGlobal` across `GETGLOBAL`, `GETIMPORT`, and `_G` string lookups (`GETTABLE`/`GETTABLEKS`). Closures read `meta.env` directly after `setfenv`, validate `LoadOptions` in `cloneFunction`, and tighten `resourceLimits` element-wise when cloning across environments.
`VM/Internal/HostEnv.luau` isolates host `getfenv`/`setfenv` calls outside the execution engines so `@native` and `safeenv` stay intact.
