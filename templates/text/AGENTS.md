# For agents working on this app

This is a text module in [punk-lang](https://github.com/eelcoh/punk) on the
`text` platform: one pure function `run : Str -> Str`, built as WebAssembly
and called from JavaScript. Read the language reference first:
`~/.punk/current/share/punk/llms.txt` (or `src/punk/llms.txt` in the punk
repository).
See **Style** in that reference for module boundaries and readable functions.

## Rules

- punk is Elm-like: `f a b`, `fn x =`, `case ... of`, `|>`, `Maybe`,
  `Result`. When in doubt, do what Elm does. There are no loops: use
  `List.*`, `fold`, or recursion.
- Every top-level function has a type annotation.
- No `crash` or `dbg` outside `expect` tests. An error the caller should
  see (bad input) goes in `run`'s output, for example as JSON
  `{"ok": false, "error": ...}`, never as a crash.
- `punk fmt` decides the layout. Every `.punk` file is formatted.
- Before you say a change is done, the loop below is clean and the tests pass.
- `run` has no effects, and `punk.toml` has no `[capabilities]`: the text
  platform gives none. Input and output are one `Str` each way; use the
  `json` package for structure.
- Keep the logic in modules that don't know where they run, so a `cli`
  app can share them for a command-line version.

## Work loop

```
punk fmt src/Main.punk
punk check --json src/Main.punk # fix the first problem, repeat
punk test                       # the expect tests
punk build                      # build/<name>.wasm, .mjs and .cjs
```

The skill `punk-check-loop` explains the error codes.

## Calling it

`load(bytes)` from `build/<name>.mjs` (or `.cjs`) checks the module and
returns `{ run, live }`. `run(text)` returns the output text, or throws a
`PunkError` (`kind` "crash", "trap", "input" or "load"). Input is capped
at 64 MiB (`load(bytes, { maxInput })`).
