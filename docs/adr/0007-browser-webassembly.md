# ADR 0007: WebAssembly as the punk-lang Browser Target

**Status** — Proposed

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

Compile deployable browser apps directly to WebAssembly through Roc. Define
a separate browser platform that specifies the app entry points and available
effects. Use a small JavaScript host to instantiate the module, deliver browser
events, and apply updates to the page. Add browser capabilities such as storage
and HTTP when an app requires them, with explicit platform APIs for each.

Keep target selection in the toolchain and browser capabilities in the platform.
The CLI, server, and TUI retain their own hosts. Editable snippets have a
separate execution model described in [ADR 0008](0008-editable-examples.md).

## Consequences

The browser platform needs an interface for events, values, and errors across
the host boundary. The first implementation should check memory ownership and
string encoding at that boundary. Browser APIs remain available through the
host. The shape of a general UI API can follow an actual application.

## First Milestone

Build a small Punk app using the pinned compiler and a minimal wasm32 platform.
Serve the resulting module over HTTP, load it in a browser, deliver one UI
event, and render the updated result. Record the build command, required
imports and exports, and how the host handles a failed call. Use those results
to determine the next browser platform APIs.

The [counter example](../../platforms/browser/README.md) exercises this path.
The host calls the exported `update` function with a Wasm i64, renders the
returned i64, and reports a trap if the call fails. The counter module
requires no browser imports. Chromium verified that clicks advance the
displayed count.
