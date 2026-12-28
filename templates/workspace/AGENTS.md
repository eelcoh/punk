# For agents working in this repository

This is a workspace of [punk-lang](https://github.com/eelcoh/punk): apps in
`apps/` and the libraries they share in `libs/`. Read the language reference
first: `~/.punk/current/share/punk/llms.txt` (or `src/punk/llms.txt` in the
punk repository), and the skill `punk-workspace`.

## Rules

- punk is Elm-like: `f a b`, `fn x =`, `case ... of`, `|>`, `Maybe`,
  `Result`. When in doubt, do what Elm does. There are no loops: use
  `List.*`, `fold`, or recursion.
- Every top-level function has a type annotation.
- No `crash` or `dbg` outside `expect` tests. Return `Result` with your own
  error tags.
- What the apps send each other is a type with its JSON codec in
  `libs/contract`, with a round trip test, a test on a fixed JSON text and
  tests on wrong input. Never change the fixed text to make a test pass:
  older pages still send it.
- Database rows stay in the server and the page's model in the browser app.
- A library has no `Platform` imports and no `[capabilities]` (P805). It
  can use other libraries and pure packages.
- Each app's `punk.toml` says what that app may do. It is the person's:
  never widen it on your own. When a feature needs more (error P501), name
  the line it needs in your answer or PR, as a change for review.
- Every member is written for the release in `[workspace] punk`. A member
  has no version of its own.

## Work loop

In the folder of the member you change:

```
punk fmt
punk check --json src/Main.punk # fix the first problem, repeat
punk test
```

Before you say a change is done, at the root:

```
punk fmt
punk check --schema             # the server's record, after a change it uses
punk check
punk test
punk build
```

Commit the change in `apps/*/.punk/capabilities.json` with the code. An
error names the member it is in, by the path from the root or by the line
above it.

Skills: `punk-workspace`, `punk-check-loop`, `punk-endpoint` (a new route),
`punk-browser-app` and `punk-migration`.
