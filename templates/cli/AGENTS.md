# For agents working on this app

This is a command-line app in [punk-lang](https://github.com/eelcoh/punk) on
the `cli` platform (`platform "cli"`). Read the language reference first:
`~/.punk/current/share/punk/llms.txt` (or `src/punk/llms.txt` in the punk
repository).
See **Style** in that reference for module boundaries and readable functions.

## Rules

- punk is Elm-like: `f a b`, `fn x =`, `case ... of`, `|>`, `Maybe`,
  `Result`. When in doubt, do what Elm does. There are no loops: use
  `List.*`, `fold`, or recursion.
- Every top-level function has a type annotation.
- No `crash` or `dbg` outside `expect` tests. Return `Result` with your own
  error tags.
- `punk fmt` decides the layout. Every `.punk` file is formatted.
- Before you say a change is done, the loop below is clean and the tests pass.
- `punk.toml` says what the app may do (the clock, randomness, the log,
  files, which tables with which operations). It is the person's: never
  widen it on your own. When a feature needs more (error P501), name the
  line it needs in your answer or PR, as a change for review.

## Work loop

```
punk fmt src/Main.punk
punk check --json src/Main.punk # fix the first problem, repeat
punk test src/Main.punk         # the expect tests
punk run                        # run it from the project directory
punk build                      # write the executable to build/
```

The skill `punk-check-loop` explains the error codes.

## What the app can do

Only what the `cli` platform gives: `Stdout`, `Stderr`, `Stdin`,
`File`, `Arg`, `Clock`, `Random`. There is no network.
