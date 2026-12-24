---
name: punk-text-module
description: Use when building a pure text-to-text function in punk for JavaScript (a VS Code extension, a Node script, a web page): the "text" platform, `run : Str -> Str` built as WebAssembly with a loader, JSON in and out. Also when moving such logic from Elm or JavaScript to punk.
---

# Build a text module

A text module is one pure function, `run : Str -> Str`, on the `text`
platform. `punk build` makes `build/<name>.wasm` and the loaders
`build/<name>.mjs` and `build/<name>.cjs`. It has no effects: no files,
network, clock, randomness or log, so `punk.toml` has no `[capabilities]`.
`examples/text-module` is the model, with its Node test `test.mjs`.

## Steps

1. **Start.** `punk new text <name>`, or a `punk.toml` with
   `[app]` and `platform = "text"`, and `src/Main.punk` starting with
   `module Main exposing (run)`.
2. **Domain first.** Put the logic in modules that know nothing about the
   platform (`src/Banner.punk` in the example): types, a `Json.Decode`
   decoder for the request, and pure functions that return `Result`. A
   `cli` app can then share them for a command-line version. If Roc
   crashes with "Boxy lowering invariant violated" (#439), put the
   top-level decoders built with `andThen` or Pipeline-style `optional`
   inside `D.lazy (fn _ = ...)`.
3. **The boundary.** `run` decodes the request (JSON text), calls the
   domain, and encodes the answer. An error the caller should handle (bad
   input, a value out of range) is an answer, such as
   `{"ok": false, "error": "..."}`, never a crash: only a real crash
   (an integer overflow, out of memory) throws, as a `PunkError`.
4. **Tests.** `expect`s on the domain modules (`punk test`), and a small
   Node script that loads the built module and checks a few answers,
   including non-ASCII text, an app error and `live()` back at 0 after many
   calls (see `examples/text-module/test.mjs`).
5. **Call it.**

   ```js
   import { load, PunkError } from "./build/<name>.mjs";
   const app = await load(await readFile("build/<name>.wasm"));
   const answer = JSON.parse(app.run(JSON.stringify(request)));
   ```

   In CommonJS (a VS Code extension), `require("./build/<name>.cjs")`. A
   call blocks its thread; run it in a Worker to keep a page responsive.
   `load(bytes, { maxInput })` changes the 64 MiB input cap.

## Check

- `punk fmt`, `punk check --json src/Main.punk`, `punk test`.
- `punk build`, then the Node script passes.
- A large module (megabytes, minutes to build) can use `opt = "size"` under
  `[app]`: much smaller and faster to build, but several times slower to
  run. Measure both on real input before you switch (#437).
- `punk.toml` has no `[capabilities]` or `[limits]` (a text module has no
  effects; punk check refuses them).
