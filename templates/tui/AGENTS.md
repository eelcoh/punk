# For agents working on this app

This is a terminal app in [punk-lang](https://github.com/eelcoh/punk) on the
`tui` platform (`platform "tui"`), in the Elm architecture:
`main = { init = init, update = update, view = view, subscriptions = subscriptions }`. Read the language reference first:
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
- `update`, `view` and `subscriptions` are pure. Effects are `Cmd`s that the
  platform runs, and they answer with a `Msg`. Keys and timers come in only
  through `subscriptions`.

## Work loop

```
punk fmt src/Main.punk
punk check --json src/Main.punk # fix the first problem, repeat
punk test src/Main.punk         # the expect tests next to the code
punk test                       # the app on ambit's sim terminal
punk run                        # run it from the project directory
punk build                      # write the executable to build/
```

Skills: `punk-check-loop`, `punk-tui-screen` (a new screen, key or effect),
`punk-tui-host-command` (work the program that runs the app does for it),
`punk-port-tui` (porting an existing Rust TUI into punk).

## What the app can do

Only what the `tui` platform gives: keys, paste and resize (`Sub`),
`File.read` and `File.list` in the app's folder, `Clock.now` and
`Clock.every`, and `Cmd.after`. Anything else is a host command that the
program running the app implements: listed under `[tui.commands]` in
`punk.toml`, used with `Command.run` or `Command.start`.
