---
title: Security & Sandbox
description: Sandbox trust boundaries, preset policies, DoS controls, bytecode verification, and vulnerability reporting.
outline: deep
sidebar_position: 4
---

# Security & Sandbox

Ouro runs untrusted guest code inside a pure-Luau register VM (`v3`–`v14`) with isolated environments, named safety presets, resource caps, cross-sandbox introspection isolation, and static bytecode verification.

```text
Untrusted Source or Bytecode
  │
  ▼  1. Compile & Verify Gate
     mode = "text", allowDirectives = false, maxInstructions,
     Verifier bounds & metatable checks (rejects v100)
  │
  ▼  2. Environment Isolation
     inheritHost = false, library allowlist, locked metatables,
     isolated PCG32 RNG, cross-sandbox introspection filter
  │
  ▼  3. Runtime Budgets & Resource Caps
     instructionLimit, callLimit, timeout, interrupt,
     ResourceLimits & step-budgeted PatternMatch
  │
  ▼  Host Runtime (explicit capability wrappers only)
```

## Hardened Sandbox Baseline

Start with [`Ouro.sandbox`](/api/Ouro#sandbox-1) using `preset = "strict"` (or `preset = "balanced"` if guests need `buffer`, `coroutine`, and `os`). Call `:fork()` to create an isolated child environment per user or script.

```luau
--!strict
local Ouro = require("./ouro")

local policy = Ouro.sandbox({
	preset = "strict",
	globals = {
		-- Expose only explicit capability functions, never raw Roblox services or host tables
		clamp = math.clamp,
	},
})

local untrustedSource = "return clamp(500, 0, 100)"
local guest = policy:fork()
local ok, result = guest:run(untrustedSource)
assert(ok and result == 100)
```

For one-shot untrusted strings, [`Ouro.run`](/api/Ouro#run) applies the same protection in a single call.

```luau
--!strict
local Ouro = require("./ouro")

local ok, result = Ouro.run("return string.upper('safe')", {
	preset = "strict",
})
assert(ok and result == "SAFE")
```

Both `Ouro.run` and `sandbox:run` treat `string` inputs as `mode = "text"` by default, so user-submitted text is never interpreted as binary bytecode even if it begins with bytecode version header bytes. If you accept binary bytecode from an untrusted source, verify it first with [`Ouro.Bytecode.verify`](/api/Bytecode#verify) and execute it under a budgeted sandbox via `sandbox:load(bytecode, { mode = "binary" })` or `Ouro.run(bytecode, { preset = "strict", mode = "binary" })`. Low-level [`Ouro.VM.loadBytecode`](/api/VM#loadbytecode) verifies structure, but it does not apply a sandbox preset unless you configure limits explicitly.

## Safety Presets Compared

| Boundary | `"strict"` | `"balanced"` (default) | `"trusted"` |
| :--- | :--- | :--- | :--- |
| Standard libraries | `base`, `bit32`, `math`, `string`, `table`, `utf8`, `vector` | `"strict"` + `buffer`, `coroutine`, `os` | All standard libraries |
| `debug` library | Omitted | Omitted | Included (sandbox-scoped) |
| `getfenv` / `setfenv` | Included (sandbox-scoped) | Included (sandbox-scoped) | Included (sandbox-scoped) |
| `inheritHost` | `false` | `false` | `false` |
| `allowDirectives` (`--!optimize`, `--!native`, `@native`) | `false` (ignored) | `false` (ignored) | `true` |
| `instructionLimit` | `250,000` | `1,000,000` | Unlimited |
| `callLimit` | `64` | `128` | VM ceiling (`20,000`) |
| `timeout` | `0.05s` | `0.5s` | Unlimited |
| `maxInstructions` (compiler output) | `100,000` | `500,000` | `2,000,000` |
| `maxStringLength` / `maxBufferSize` | `64 KiB` | `1 MiB` | Unlimited |
| `maxTableSize` | `4,096` | `65,536` | Unlimited |
| `maxPatternLength` / `maxPatternSteps` | `128` / `25,000` | `256` / `100,000` | Unlimited |
| `maxMemoryBytes` | `4 MiB` | `16 MiB` | Unlimited |

Low-level [`Ouro.load`](/api/Ouro#load) does not apply a preset automatically; pass explicit limits or use `Ouro.run` / `Ouro.sandbox` for untrusted code.

## Sandbox Boundaries & Threat Mitigations

- **Isolated Environments:** Every sandbox and default `Ouro.load` creates a fresh pure-Luau environment (`inheritHost = false`). Even when `inheritHost = true`, `script` and `loadstring` are omitted and `_G`, `getfenv`, `setfenv`, `debug`, `error`, and `xpcall` remain sandboxed. Each `:fork()` overlay owns an independent `64`-bit `PCG32` `math.random` generator state so guests cannot observe or perturb host or sibling RNG sequences.
- **Cross-Sandbox Introspection Isolation:** Guest `getfenv`, `setfenv`, `debug.info`, and `debug.traceback` filter out host frames and closures belonging to other sandboxes or contexts (including level-`0` C-frame probes and both live and dead foreign coroutines). Guests cannot extract host functions, mutate another sandbox's environment, or read another sandbox's stack frames.
- **Locked Metatables & String Method Blocking:** `getmetatable("")` returns `"The metatable is locked"` on both standalone Luau and Roblox. Writable and forked environments lock `__metatable = "locked"`, and `readOnly = true` freezes the table (or returns a locked proxy under `inheritHost = true`). When `"string"` is omitted from `libraries`, VM dispatch also blocks string indexing and method calls (`("abc"):upper()`, `("").find`).
- **CPU, Recursion & Memory DoS Controls:** Combine `instructionLimit`, `timeout`, `callLimit`, and `resourceLimits`:
  - Standard-library constructors, formatters, and VM table writes (`string.rep`, `format`, `pack`, `char`, `upper`, `lower`, `reverse`, `sub`, `unpack`, `table.create`, `table.insert`, `table.concat`, `table.move`, `table.clone`, `rawset`, `SETTABLE`, `SETTABLEKS`, `SETTABLEN`, `buffer.create`, `utf8.char`, `os.date`, `newproxy`) pre-check output sizes and enforce `maxTableSize` and `maxMemoryBytes` (`maxTableSize` bounds table constructors, `SETTABLE*` writes, `rawset`, and `table.*` operations, while new key allocations also charge `maxMemoryBytes` at `32` bytes per new key).
  - Pattern APIs (`string.find`, `match`, `gmatch`, `gsub`) run through a step-budgeted Luau `0.750` matcher (`maxPatternLength`, `maxPatternSteps`) with streaming replacement length checks to stop catastrophic backtracking (ReDoS) and exponential `gsub` bombs.
  - Same-context `pcall`, `xpcall`, and `coroutine.resume` cannot swallow `instructionLimit`, `timeout`, `interrupt`, or `maxMemoryBytes` aborts.
  - Compiled host loops enforce chunked instruction budgets with exact OSR bailouts so `instructionLimit`, `timeout`, and `interrupt` cannot be bypassed on hot loop paths.
  - Environment changes or host-wrapper taint increment `policyEpoch` to deoptimize compiled protos cleanly so updated guards take effect immediately.
  - `allowDirectives = false` ignores `--!optimize`, `--!native`, and `@native` directives completely so guest source cannot override caller optimization levels or emit native proto flags, while `CompileOptions.maxInstructions` caps total emitted bytecode words.
- **Hostile Bytecode & IR Hardening:** Binary bytecode (`v3`–`v14`) and in-memory `ProtoModule` tables pass static header, bounds, constant, import, jump-alignment, fastcall-target, upvalue-capture, and child-proto checks before any closure is instantiated. Experimental class bytecode (`v100`) is rejected cleanly. `Verifier`, `BytecodeCodec`, `BytecodeDisassembler`, and `VM.loadProto` reject metatable-tainted `ProtoModule`, proto, code, constant, and debug tables so hostile `__index` metamethods cannot execute during verification or deserialization.

## Host API Hygiene Checklist

When exposing host functions in `globals` (especially in Roblox):

1. Wrap host capabilities in thin Luau functions that validate argument types and ranges before calling Roblox engine APIs.
2. Never expose raw mutable host tables, `game`, `script`, `require`, `getfenv`, or `Instance` references you do not want guests to traverse (`.Parent`, `:GetDescendants()`).
3. Keep `readOnly = true` if scripts should not persist globals between runs, or `:fork()` a fresh child sandbox per execution.
4. Set an explicit `interrupt` callback if you need host-driven cancellation between instruction chunks.

## Supported Versions & Reporting a Vulnerability

Ouro tracks pinned official Luau releases (currently `0.750`). Security fixes target the latest released minor series on `main` and the runtime-only `dist` branch.

To report a sandbox escape, verifier bypass, or DoS vulnerability, open a private [GitHub Security Advisory](https://github.com/kohltastrophe/ouro/security/advisories/new) with a minimal reproducer, expected behavior, and observed impact instead of filing a public issue.
