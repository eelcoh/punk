# ADR 0008: Editable Examples for punk-lang

**Status** — Accepted (2026-12-09)

## Context

Package documentation and the playground need editable examples. Documents
can use the same runner, while a reactive notebook also needs to manage
dependencies between cells. The pinned Roc revision builds a REPL Wasm module
with evaluation, diagnostics, virtual modules, and one session per instance.
The REPL uses an interpreter and advertises no platform effects. Reusing it for
Punk still requires proving that the Punk translator, rules, package inputs,
and source locations work through that entry point.

[Package docs #129](https://github.com/eelcoh/punk/issues/129) ·
[Playground #121](https://github.com/eelcoh/punk/issues/121) ·
[Reactive notebook #120](https://github.com/eelcoh/punk/issues/120) ·
[Roc REPL protocol](https://github.com/eelcoh/roc/blob/35166e0ce10c82cfefca6dc2e7552a1f5c94d70b/src/repl_wasm/protocol.d.ts)

## Options Considered

- **Evaluator running in Wasm.** Reuse the pinned Roc REPL where feasible.
  Check the download size, startup and rerun latency, and diagnostic fidelity.
- **Compile each edit to Wasm.** Use the production code-generation path for
  edited source. This needs a compiler and linker in the browser or a remote
  build, plus a way to manage session state across builds.
- **Hosted execution.** Use a backend for examples that need real server
  effects, or revisit this path if the browser evaluator misses its usability
  goals. Each run needs a request and the service needs execution isolation.

## Decision

The stable API is the runner interface shared by package docs, documents,
the playground, and notebooks. A run accepts Punk source, pinned package
inputs, and requested results. It returns typed values or diagnostics in
Punk source coordinates when a location is available. The runner supports
reset and interrupt. The prototype fixes the package inputs at build time.

The Roc REPL is a replaceable implementation. Its `build-repl-wasm` build
step, `InstallFile` layout and request protocol are private to the pinned
Roc revision. An upstream sync may require adapting the build or the worker
adapter. Consumers depend on the Punk runner interface. The compiler is
authoritative for Punk semantics and the interpreter gives an interactive
preview. The browser host for compiled apps is a separate boundary
described in [ADR 0007](0007-browser-webassembly.md).

Apply Punk translation and design rules to every runnable submission, including
edits. Initially expose effect-free examples. Run evaluation in a restartable
Web Worker and discard results from superseded runs. The caller terminates
the worker after five seconds of evaluation or thirty seconds of engine
loading. Give each example an isolated session by default and let a document
explicitly share a session between blocks. Use the same content-pinned
packages in CI and in the browser, following [ADR 0003](0003-package-versions.md).

Before enabling shared notebooks with capabilities, present the requested
effects per notebook and obtain the reader's consent for that notebook.
A shared notebook opens with effect-free evaluation until the reader grants
the requested effects. Reconfirm when the requested capability set changes.

Docs show checked output before scripts load. Keep real server behavior in
the existing test environment or a hosted demo. Use named fixtures when
demonstrating simulated effects in the browser.

## Consequences

The runner can serve a reactive notebook, whose cell dependency graph and
invalidation belong to the notebook. Production browser applications use
the direct compilation path in [ADR 0007](0007-browser-webassembly.md).

## Next Steps

1. **Prove the runner with one package example.** Use an effect-free JSON encode
   or decode example alongside the [generated API reference](../tutorial/src/package-api.md).
   Use one pinned dependency snapshot
   for the displayed source, CI-checked output, and browser runner. Verify a
   successful edit, a diagnostic located in the original Punk source, a rejected
   Punk rule violation, and cancellation followed by a successful fresh run.
   Measure download size, cold startup, and rerun latency before committing to
   the evaluator implementation. [#129](https://github.com/eelcoh/punk/issues/129)
2. **Reuse the runner for documents and the playground.** Give the docs a
   reusable block with checked output and an opt-in editor. Let the playground
   open the same source with its pinned dependencies. In parallel, build the
   mdBook notes walkthrough from source anchors and outputs verified by the
   HTTP/Postgres spec. An optional local block can demonstrate request
   validation with fixtures. [#121](https://github.com/eelcoh/punk/issues/121) ·
   [#60](https://github.com/eelcoh/punk/issues/60)
3. **Prototype notebook sessions, then decide reactivity.** Start with Run All
   rebuilding one session from notebook source. Use edits, deletions, and
   failed cells to verify that old definitions and results cannot survive a
   rebuild. Then decide how to discover cell dependencies, invalidate results,
   handle cycles and failed cells, and rerun affected cells.
   [#120](https://github.com/eelcoh/punk/issues/120)

The browser app milestone in ADR 0007 can proceed in parallel with the runner
prototype. Each exercises a different path in the pinned compiler.

## Notebook Prototype

The notebook starts with whole-document reevaluation. Cells share the
definitions of a single Punk module, which the compiler checks on every run.
Editing any cell clears all results and cancels an active run. With rerun
enabled, the editor waits for typing to pause and submits the latest
document. Each run replaces the evaluator's virtual modules and definitions.
If the module fails to check or a result fails to evaluate, the page displays
the error instead of publishing partial results.

This gives the prototype deterministic removal and rename behavior. Selective
reruns can follow when the compiler can identify dependencies between cells.

## Prototype Results

The browser runner embeds `Encode` and `Value` from the JSON package shipped
in the verified punk-lang v0.1.8 release. The site build checks both source
hashes. When JSON has its own published bundle, use that content pin for
the same inputs. Docs CI verifies the displayed values and representative
edits against native executables built with the checkout's compiler and the
same JSON sources. A mismatch fails the site build. The check covers the JSON
encoder, notes validation, shopping list, notebook and compiled counter.

The downloadable engines total about 7.4 MB with gzip
compression and load on the first run. On the development machine, the
first JSON evaluation took about 2.6 seconds and an edit took 1.4 seconds
in the Node smoke test.

The translator reports Punk source locations for syntax and design-rule
errors. The pinned REPL can return a module type error without a usable
location or message. Importing the package's generic `Decode` module also
trapped in this REPL build. The notes demo uses `Value.parse` and checks
the expected fields in Punk. The integration specs exercise the actual
server decoder against Postgres.

## Roadmap

The [notebook roadmap](../notebook-roadmap.md) defines the next publication
milestone and the acceptance checks for dependency-based reruns.
