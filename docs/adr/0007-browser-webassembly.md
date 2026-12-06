# ADR 0007: WebAssembly as the punk-lang Browser Target

**Status** — Spike. The counter exercises the target and one host call.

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
