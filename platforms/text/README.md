# The text platform

A text module: one pure function, `run : Str -> Str`, as WebAssembly, for
Node, a VS Code extension or a web page
([ADR 0007, amendment "a text module platform"](../../docs/adr/0007-browser-webassembly.md)).

```toml
[app]
platform = "text"
```

```punk
module Main exposing (run)

run : Str -> Str
run input =
    "Hello, ${String.trim input}!"
```

`punk build` writes `build/<name>.wasm` and copies the loader next to it as
`build/<name>.mjs` (ES module) and `build/<name>.cjs` (CommonJS). `punk test`
runs the app's `expect`s. A text module has no effects, so its `punk.toml`
has no `[capabilities]` or `[limits]`. `examples/text-module` is an example
with a Node test.

A text module is built for speed by default. `opt = "size"` under `[app]` in
`punk.toml` (or `punk build --opt=size`) builds it for size instead. That only
pays off for a large module: the JSON Schema renderer goes from 5 MB and an
8-minute build to 0.67 MB and 1 minute, but renders about 7 times slower and
needs twice the memory. A small module gets bigger (#437).

## From JavaScript

```js
import { readFile } from "node:fs/promises";
import { load, PunkError } from "./build/greeter.mjs";

const app = await load(await readFile("build/greeter.wasm"));
app.run("Ada"); // "Hello, Ada!"
```

- `load(bytes, options)` takes the `.wasm` bytes or a compiled
  `WebAssembly.Module`, checks that the module imports only
  `env.punk_error`, has every export of the contract below and speaks its
  version, and returns `{ run, live }`. `instantiate(module, options)` does
  the same without awaiting.
- `run(text)` returns the output text. A crash in the app throws a
  `PunkError` with `kind` `"crash"` (with the app's message) or `"trap"`,
  and the next call gets a fresh instance. Errors that belong to the app
  come back in its output.
- `options.maxInput` (default 64 MiB): longer input is refused with a
  `PunkError` of kind `"input"` before the module sees it.
- `options.maxMemory` (default 256 MiB): wasm memory never shrinks, so
  after a call that leaves the memory larger than this, the instance is
  replaced.
- `live()` is the number of the module's allocations that are live; 0
  between calls, unless something leaks. For tests.

A call blocks the thread it runs on. To keep a page or an extension host
responsive, run it in a Worker; the loader works the same there.

## The contract

The module imports `env.punk_error(ptr, len)` and nothing else, and exports
`memory`, `punk_abi() -> 1`, `punk_input(len) -> ptr`, `punk_run() -> ptr`,
`punk_output_len() -> len`, `punk_release()` and `punk_live() -> count`.
Text is UTF-8 both ways. The input belongs to the app once `punk_run` is
called; the output belongs to the module until `punk_release`, so the
loader decodes it first. One call at a time per instance.

## Layout

- `main.roc`: the platform: it requires `run : Str -> Str` and has no
  modules.
- `host/`: the host, a Rust `no_std` crate with no dependencies: the
  exports above, an allocator in power-of-two size classes
  (`host/src/heap.rs`), and `roc_crashed` through `punk_error`.
  `host/build.sh` builds it as one relocatable wasm object,
  `targets/wasm32/host.wasm`, which Roc's wasm32 linker links with the app
  (`sh test/setup.sh` runs it; the release ships the built file).
- `loader/text.mjs`: the loader; `loader/text.cjs` is made from it by
  `loader/cjs.sh`.

`sh test/text-module.sh` builds `examples/text-module` and runs its Node test.
