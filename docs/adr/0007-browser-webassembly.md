# ADR 0007: WebAssembly as the punk-lang Browser Target

**Status** — Spike. The counter exercises the target and one host call. The amendment below, a text module platform, is Accepted (2026-12-23).

## Context

Punk translates source to Roc and uses Roc for type checking and code
generation. The platform defines available effects, and the host implements
them. The pinned Roc revision has a wasm32 build path that links a relocatable
app against Wasm platform inputs. That capability still needs to be exercised
with a Punk browser platform.

[Punk architecture](../tutorial/src/architecture.md) ·
[Roc build path](https://github.com/eelcoh/roc/blob/35166e0ce10c82cfefca6dc2e7552a1f5c94d70b/src/cli/main.zig)

## Options Considered

- **Direct Wasm through Roc.** Reuse the compiler backend and platform model.
  Supply browser integration through a host.
- **JavaScript code generation.** Use the browser's JavaScript runtime as the
  compilation target. This would require a backend and runtime semantics that
  Punk would have to maintain alongside its Roc path.
- **Server-rendered UI with server-side Punk execution.** Reuse the server
  platform for workloads that need server effects. Interactive computations
  require a request when they depend on that server.

## Decision

Use WebAssembly as the target for deployable browser apps. The counter uses
the pinned Roc wasm32 backend and a Zig host to exercise that target. Both
are incubation implementations. The planned compiler lowers typed IR to
Rust, with a Rust host targeting wasm32. The host belongs in punk-lang.
The browser spike stays outside ambit's platform API.

Keep target selection in the toolchain and browser capabilities in the platform.
The CLI, server, and TUI retain their own hosts. Editable snippets have a
separate execution model described in [ADR 0008](0008-editable-examples.md).

## Browser host contract

The stable boundary is the Punk platform's language-neutral host contract.
The host delivers typed events, receives values and structured errors, and
performs the effects granted to the app. Crossing the boundary requires an
explicit representation for strings and records and an ownership rule for
each buffer. The first browser application will exercise and establish those
details. The spike demonstrates a scalar Wasm call and copies a UTF-8 error
message from Wasm memory during the callback, while it is still valid. The
JavaScript adapter displays that message for a failed call. Debug output
and a general UI API are future work.

## Browser capabilities

The first application will select `[app] platform = "browser"` in `punk.toml`.
It declares storage access, fetch origins and timers there. The compiler
derives the app's actual capability use in `capabilities.json`. The build
uses the allowed capabilities to configure the browser host and generate a
Content-Security-Policy. `connect-src` admits only declared origins and the
app's own origin when explicitly needed. The policy prohibits inline scripts
and JavaScript `unsafe-eval`. Wasm compilation may use `wasm-unsafe-eval`
where required. The policy and host grants ship with the first application.
Fonts come only from files in the project, listed under `[fonts]` in
`punk.toml`: the build copies them next to the page and declares them in a
stylesheet of its own, and the policy's `font-src` is `'self'`. A page never
loads a font from another origin ([#366](https://github.com/eelcoh/punk/issues/366)).
[Content Security Policy Level 3](https://www.w3.org/TR/CSP3/#directive-script-src)

## First Milestone

Build a small Punk app using the pinned compiler and a minimal wasm32 platform.
Serve the resulting module over HTTP, load it in a browser, deliver one UI
event, and render the updated result. Record the build command, required
imports and exports, and how the host handles a failed call. Use those results
to determine the next browser platform APIs.

The [counter example](../../platforms/browser/README.md) exercises this path.
The adapter calls the exported `update` function with a Wasm i64 and renders
the returned i64. The host can report a failed call through `env.report_error`.
Chromium verified that clicks advance the displayed count.

## Amendment: a text module platform

- **Status**: Accepted (2026-12-23)
- **Context**: [#368](https://github.com/eelcoh/punk/issues/368),
  [#372](https://github.com/eelcoh/punk/issues/372) (diagram tools),
  [#297](https://github.com/eelcoh/punk/issues/297) (web renderer),
  [ADR 0022](0022-toolchain-simplification.md) (prebuilt hosts)

### Problem

The diagram tools (a sequence diagram generator and a JSON Schema viewer)
are pure functions: text in, text out. They run in Node (a CLI), in the
VS Code extension host and in a browser page. A proof on 2026-12-22 wrote
the whole sequence generator in punk and built it with
`punk build --target=wasm32`. On 4,000 random inputs its SVG and its parser
errors matched the Elm version. But it needed a hand-written Roc platform,
a 90-line Zig host and a JavaScript adapter, none of which an app developer
should write.

The browser counter above shows the target works, but it passes one `I64`.
Text needs a rule for who owns each buffer, and an app needs a platform it
can name in `punk.toml`.

### Decision

1. **A platform for one pure function.** It ships with punk, next to `cli`,
   `server` and `tui`. The app exposes one function:

   ```punk
   module Main exposing (run)

   run : Str -> Str
   run request =
       ...
   ```

   ```toml
   [app]
   platform = "text"
   ```

   The platform has no effects: no clock, files, network, randomness or log.
   A `[capabilities]` entry in its `punk.toml` is an error (P502). Structured
   input and output go through the `json` package; the boundary stays one
   `Str` each way, so the contract below doesn't grow with each app.
2. **Its name is `text`.** It says what crosses the boundary, as `cli`,
   `server` and `tui` say what the program is. Other names considered:
   `module` (too general: every punk file is a module), `wasm` (names the
   target, and the web renderer is wasm too), `worker` (suggests threads and
   messages).

   The function is `run`, not `main`. In punk, `main!` is a program's
   entry point and has effects (the `!`); `run` is a pure `Str -> Str` that
   a caller may call many times in a row. As in Elm, where `main` is a
   `Program` and not a function, the name says what kind of thing it is.
   The JavaScript side calls it `run` too, so one name covers both sides.
3. **`punk build` makes two files.** For this platform the target is always
   wasm32, so no `--target` is needed. `punk build` writes `<name>.wasm` and
   `<name>.mjs`, a loader of about 60 lines that exports
   `load(bytes) -> { run(text) }`, plus `<name>.cjs`, the same loader for
   CommonJS (VS Code extensions and older Node scripts). The loader is part of
   punk's release, not of the app; the build copies it.

   The module is built for speed by default. `opt = "size"` under `[app]`
   (or `punk build --opt=size`) builds it for size instead: much smaller and
   faster to build for a large module, but slower to run
   ([#437](https://github.com/eelcoh/punk/issues/437)).

   **A command-line tool comes from the `cli` platform, not from this one.**
   The `text` platform builds only wasm. A native text-in, text-out binary
   already works with `cli`, which has `Stdin.readAll!` and builds a native
   binary. Put the logic in a shared module, and import it from both a
   `text` app (for the extension or a web page) and a `cli` app whose `Main`
   is a few lines:

   ```punk
   main! = fn _ =
       Stdout.line! (Sequence.render (Stdin.readAll! ()))
   ```

   Both builds come from one codebase, and the `text` platform needs no
   native host. A native target for `text` itself can come later as an
   amendment if a case needs it.
4. **The boundary contract.** The module imports exactly one function,
   `env.punk_error(ptr, len)`, and exports:

   | Export | What it does |
   | --- | --- |
   | `punk_abi() -> version` | the version of this contract, `1`; the loader refuses any other |
   | `memory` | the module's memory |
   | `punk_input(len) -> ptr` | allocates room for `len` bytes of UTF-8 input and returns where to write them |
   | `punk_run() -> ptr` | runs `run` on that input; returns where the output's bytes start |
   | `punk_output_len() -> len` | the output's length in bytes |
   | `punk_release()` | frees the output |
   | `punk_live() -> count` | how many host allocations are live; for tests |

   **Ownership.** The input buffer belongs to the module from the moment
   `punk_run` is called: the loader writes it once and never touches it
   again, and `run` frees it when it no longer needs it, as Roc frees any
   `Str`. The output belongs to the module until `punk_release`; the loader
   copies it out (decodes it into a JavaScript string) before it calls
   anything else, because a call may grow the memory and move or detach the
   buffer. The loader makes a new `Uint8Array` view after every call for
   the same reason. Text is UTF-8 both ways; the loader encodes and decodes
   with `TextEncoder` and a strict `TextDecoder`.

   **One call at a time.** A module instance is not reentrant: `run` is
   pure and synchronous, and the loader never calls it again before it has
   copied the output and released it. A call blocks the thread it runs on;
   running it in a Worker, to keep a page or the extension host responsive,
   is the caller's choice, and the loader works the same there.

   **Checked at load.** The loader checks, before the first call, that the
   module's imports are exactly `env.punk_error`, that it has every export
   above, and that `punk_abi()` is `1`. Anything else is refused with a
   `PunkError` that says what is missing or extra: a text module can't
   reach anything else, and a module built for another contract fails at
   load, not halfway through a call.

   **Bounds.** The loader refuses input over 64 MiB before it writes
   anything (`load(bytes, { maxInput })` can lower or raise it). Wasm
   memory never shrinks, so after a call that grew the memory past 256 MiB
   the loader replaces the instance, as after a crash: one huge request
   doesn't keep its memory for the rest of the process. Both numbers are the
   loader's defaults, not part of the module.
5. **A crash is a JavaScript error, and the instance is replaced.** A
   `crash`, a failed `expect` in a test build, an integer overflow, a stack
   overflow or an out-of-memory makes the call throw a `PunkError` with the
   message (from `punk_error`) or the kind of trap. The loader then throws
   the instance away and makes a fresh one from the compiled
   `WebAssembly.Module`, so the next call starts from clean memory. A module
   whose imports are not exactly `env.punk_error` is refused by the loader
   before it runs: a text module can't reach anything else.

   Errors that belong to the app (a parse error in the input) are not
   crashes: the app returns them in its output, for example as JSON
   `{ "ok": false, "text": ... }`, as the proof does.
6. **The host is Rust, now.** ADR 0007 names a Rust host as the end state.
   A check on 2026-12-23 showed it works today: `rustc --emit=obj` for
   `wasm32-unknown-unknown` (no_std, `panic=abort`, PIC) gives a relocatable
   object that Roc's wasm32 linker accepts, and the proof built with it gives
   the same output in Node. The host is a small no_std crate in
   `platforms/text/host`: the exports above, `roc_alloc`/`roc_dealloc`/
   `roc_realloc` with a size header, `roc_crashed` calling `punk_error`.
   `roc_dbg` does nothing (a `dbg` only runs inside an `expect`, rule P102),
   and `roc_expect_failed` is a crash, through `punk_error` too, so the
   host has no import of its own beyond that one.
   It is built in the release like the other prebuilt hosts (ADR 0022) and
   shipped as `platforms/text/targets/wasm32/host.wasm`. If it ever needs
   crates (an allocator such as `dlmalloc`), the release links them into one
   relocatable object with `rust-lld -flavor wasm -r`. It uses neither ambit
   (there is no operating system to wrap) nor Zig.
7. **The web renderer builds on it.** #297 needs the same memory and string
   rules, the same crash handling and the same allocator. Its host extends
   this crate; its loader extends this loader with DOM rendering. The
   browser platform's events and effects stay its own decision.

### Consequences

- An app developer builds a text module with `punk` alone: no Zig, Rust or
  Roc platform code. The release gains one small prebuilt `host.wasm` and two
  loader files.
- Contributors who build the release need the `wasm32-unknown-unknown` Rust
  target (`rustup target add`).
- The output is one Wasm file of a few hundred KB (287 KB for the sequence
  generator, optimized for speed) that runs unchanged in Node, VS Code and
  browsers.
- Every call copies the input in and the output out. For the diagram tools
  (kilobytes per call) that cost is small; the proof decoded 700 KB of JSON
  in about 30 ms.
- CI gains a Node test of an example text module: non-ASCII text both ways,
  an app error in the output, a `crash` that throws and is followed by a
  good call, and `punk_live()` back at zero after many calls.

### Implementation

A separate issue once this amendment is accepted: the Rust host crate and
its release build, the `text` platform's `main.roc` and `targets`, `punk build`
writing the loaders, `punk new` for a text module, an example app with the
Node test in CI, and docs, `llms.txt` and a skill.
