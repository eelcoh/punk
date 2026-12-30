# For agents working on this app

This is a browser app in [punk-lang](https://github.com/eelcoh/punk) on the
`browser` platform: an `Element` page in the Elm architecture (`init`,
`update`, `view`, `subscriptions`), built as WebAssembly. Read the language
reference first: `~/.punk/current/share/punk/llms.txt` (or
`src/punk/llms.txt` in the punk repository), and the skill
`punk-browser-app`.
See **Style** in that reference for module boundaries and readable functions.

## Rules

- punk is Elm-like: `f a b`, `fn x =`, `case ... of`, `|>`, `Maybe`,
  `Result`. When in doubt, do what Elm does; for layout, do what elm-ui does.
  There are no loops: use `List.*`, `fold`, or recursion.
- Every top-level function has a type annotation.
- No `crash` or `dbg` outside `expect` tests.
- `punk fmt` decides the layout. Every `.punk` file is formatted.
- Before you say a change is done, the loop below is clean and the tests pass.
- There is no HTML, URL, inline style or script: every string is text.
  Don't build markup in a `Str`, and don't add JavaScript to the page.
- Controls are `Input.button`, `Input.text`, `Input.checkbox` and
  `Input.radio` (one of several), each with a label
  (`Input.labelHidden "..."` when it must not show). Give them an
  `Element.id` when `Cmd.focus` or a test needs them, and give the items of
  a list that changes order an id each.
- Say what the parts of the page are: `Region.mainContent` on the content,
  `Region.heading 1` (to 6) on each heading, `Region.navigation` on a row of
  links, and `Input.pressed` on a button that is on or off.
- An `Element.inFront` with a control in it is a dialog: close it from
  `Sub.onKey` (`Esc`) and from its buttons.
- HTTP goes through `Platform.Http`, with a `WebData a` in the model per
  piece of data; every origin it calls is in `punk.toml` under
  `[capabilities.http] allow` (`"self"` for the page's own).
- What the page keeps between visits goes through `Platform.Storage`, with
  `storage = true` under `[capabilities]`; values are text (JSON), and
  what comes back is input to check. `clock = true` allows `Clock.every`
  and `Time.here`. No other `[capabilities]`.
- Keep the rules of the domain in modules that don't know where they run,
  with `expect` tests, so a `tui` or `cli` app can share them.

## Work loop

```
punk fmt src/Main.punk
punk check --json src/Main.punk # fix the first problem, repeat
punk test                       # the expect tests
punk build                      # build/ with index.html and app.wasm
```

Then serve `build/` (`python3 -m http.server --directory build`) and try
it with the keyboard: Tab, Enter, Space, Esc.

The skill `punk-check-loop` explains the error codes.
