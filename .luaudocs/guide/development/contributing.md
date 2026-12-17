---
title: Contributing
description: Set up Rokit, sert, the C++ conformance oracle, benchmarks, and LuauDocs to develop Ouro.
outline: deep
sidebar_position: 1
---

# Contributing to Ouro

This guide covers developing Ouro itself, including the pure-Luau parser, compiler, VM, test suites, C++ conformance oracle, documentation site, and release workflow. If you are integrating Ouro into a project, start with [Getting Started](/guide/introduction/getting-started). See [Implementation Contracts](/guide/development/contracts) for internal module invariants.

Bug reports and pull requests are welcome. Open an issue before starting large architectural changes, and verify all local checks below pass before opening a pull request.

## Setup

- [Rokit](https://github.com/rojo-rbx/rokit): Run `rokit install` to install the tools pinned in `rokit.toml` (`luau`, `rojo`, `stylua`, `luau-lsp`, `wally`).
- Python `3.11+` (`3.12+` for upstream sync and `tools/fetch_upstream.py`): Run `python3 tools/sert.py fetch` to populate `.sert/` with the pinned [sert](https://github.com/kohltastrophe/sert) test runner and engine definitions locked in `sert.lock`.
- Node.js `22.12+`: Needed only if you preview or rebuild the [LuauDocs](https://github.com/kohltastrophe/luaudocs) documentation site.

## Repository Layout

```text
init.luau                root standalone entrypoint forwarding `@self/src`
src/                     Ouro package (Rojo root, --!strict Luau)
  init.luau              public Ouro facade and lazy submodule loader table
  Ast.luau               lossless AST table materialization and printer entrypoint
  Bytecode.luau          public bytecode codec, disassembler, verifier, and opcode tables
  Compiler.luau          low-level IR compiler (`compileProto`) and `CompilerFlags`
  Profiles.luau          built-in upstream, studio, and experimental grammar profiles
  Tokens.luau            generated Luau 0.750 token IDs and reverse name map
  Types.luau             exported public Luau type definitions
  Internal/              internal lexer, parser, arena, printer, compiler, and codec modules
  VM/                    low-level register VM facade (`init.luau`) and `Internal/` 3-tier engine
tests/                   unit, differential, coverage, fuzz, and Roblox Studio/Cloud specs
  run.luau               headless test entrypoint (`luau tests/run.luau`)
  types/                 compile-time positive and negative (`fail/`) type probes
  studio/                Roblox engine specs and grammar profile validation
docs/
  benchmarks/            reproducible comparative suite (`run.luau`, `bench.py`, `chart.py`)
.luaudocs/               VitePress guides, landing page, and static logo
.github/                 workflows, image assets, and GitHub doc stubs
tools/                   upstream sync, codegen (`generate.py`), C++ oracle build, and `sert.py`
```

Files marked as generated in headers (`src/Tokens.luau`, `src/Internal/Confusables.luau`, `src/Internal/Grammar.luau`, `src/Internal/BytecodeDefs.luau`) are emitted from official Luau sources by `tools/generate.py`. See [Upstream Tracking](/guide/development/upstream) before editing them.

## Verification

Run the full local verification pipeline via `tools/verify.py`. It checks formatting, old+new solver analysis, unit tests, and coverage (`>= 95%`). It also runs codegen tests, formal invariant proofs, doc audits, and tool tests:

```sh
python3 tools/verify.py
```

Or run individual checks directly:

```sh
python3 tools/sert.py lint
python3 tools/sert.py run --coverage --compact
python3 tools/sert.py coverage
python3 tools/sert.py audit
luau --codegen tests/run.luau -a --compact
luau tests/types/Api.luau
python3 tools/proofs/run_proofs.py
python3 tools/audit_docs.py
python3 tools/verify_doc_snippets.py
python3 -m unittest discover -s tools/tests -v
```

`tools/sert.py lint` runs `stylua --check`, `luau-lsp analyze` under both old and new solvers across `standard` and `roblox` platforms, and verifies `tests/types/` passes while every line in `tests/types/fail/` fails cleanly.

### C++ Differential, Conformance & Fuzz Oracle

To build the checksum-guarded upstream C++ reference oracle (`Luau 0.750`) and verify parser, compiler, VM, and fuzzer parity:

```sh
python3 tools/fetch_upstream.py --output /tmp/luau-upstream
python3 tools/check.py --upstream /tmp/luau-upstream --build-dir /tmp/ouro-oracle --report-dir /tmp/ouro-check
```

See [Conformance Oracle](/guide/development/oracle) for standalone oracle flags, corpus breakdowns, and fuzz options.

### Roblox Studio & Open Cloud Lanes

```sh
python3 tools/sert.py studio    # run tests/studio/test.project.json in a local Studio session
python3 tools/sert.py cloud     # build test place and run specs via Roblox Open Cloud
```

Validate Studio grammar profile flags locally with `tests/studio/profile.luau`.

## Benchmarks

Verify parity or run the comparative suite locally (`--fetch-deps` downloads pinned competitors automatically, or pass `--luaucompila`, `--finu`, and `--luauception` manually):

```sh
python3 docs/benchmarks/bench.py --fetch-deps --verify --anti-game
luau --codegen -O2 docs/benchmarks/run.luau
python3 docs/benchmarks/bench.py --fetch-deps
python3 docs/benchmarks/chart.py
```

The `benchmark` job in [`.github/workflows/ci.yml`](https://github.com/kohltastrophe/ouro/blob/main/.github/workflows/ci.yml) verifies parity and anti-gaming cliffs with `--verify --anti-game` on code changes. On releases or manual `workflow_dispatch`, it publishes `chart.svg`, `chart-small.svg`, `chart-small-codegen.svg`, `chart-interp.svg`, and `results.json` to the orphan `assets` branch. Generated `.json` and `.svg` outputs under `docs/benchmarks/` stay gitignored on `main`; inspect rendered SVGs for text clipping whenever editing `chart.py`. Local ad-hoc benchmarks and Roblox Studio scripts live in `benchmarks/` (gitignored).

## Documentation Site & `llms.txt`

The documentation site in `.luaudocs/` is built with [LuauDocs](https://github.com/kohltastrophe/luaudocs) from `src/` doc comments and guides under `.luaudocs/guide/`:

```sh
python3 tools/audit_docs.py                               # verify API doc comments & links
python3 tools/verify_doc_snippets.py                      # typecheck & execute all doc Luau snippets
npx --yes luaudocs@0.6.2 check                            # verify public API extraction & llms.txt freshness
npx --yes luaudocs@0.6.2 llms                             # regenerate root llms.txt
```

After changing any public API signature, doc comment, or guide page, run `npx --yes luaudocs@0.6.2 llms`, `python3 tools/audit_docs.py`, and `python3 tools/verify_doc_snippets.py` before committing.

## Releasing

The `release` job in [`.github/workflows/ci.yml`](https://github.com/kohltastrophe/ouro/blob/main/.github/workflows/ci.yml) uses `kohltastrophe/release` to maintain a release PR on `main` that bumps `wally.toml`, `src/init.luau`, and `.luaudocs/guide/introduction/getting-started.md` from Conventional Commits. Merging the release PR tags `v<version>`, verifies CI, builds `Ouro.rbxm` and `Ouro-<version>-package.zip` with `SHA256SUMS`, updates the runtime-only `dist` branch, and publishes to Wally.

To validate packaging locally without publishing:

```sh
rojo build default.project.json --output build/Ouro.rbxm
wally package --list
```
