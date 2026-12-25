# @app@

A browser app in [punk-lang](https://github.com/eelcoh/punk): an `Element`
page in the Elm architecture, built as WebAssembly and drawn into the page
by punk's fixed DOM shim.

```
punk build                    # build/: index.html, app.wasm and the shim
punk test                     # run its expect tests
punk fmt src/Main.punk        # format it
punk check src/Main.punk      # check it
```

Serve `build/` as static files and open it:

```
python3 -m http.server 8000 --directory build
```

`build/index.html` carries a strict Content-Security-Policy, and
`build/_headers` the same policy as HTTP headers for Netlify and Cloudflare
Pages. Another server should send those headers too.

To load data, use `Platform.Http` with `Platform.RemoteData`, and list the
origins the page calls in `punk.toml` under `[capabilities.http] allow`
(`"self"` for its own); the skill `punk-browser-app` shows how. To keep
something between visits, use `Platform.Storage` with `storage = true`
under `[capabilities]`. Besides HTTP, routes (`Platform.Nav`) and storage,
`Cmd.focus`, `Cmd.blur`, `Sub.onKey` and `Clock.every` are what the
platform gives. There is no HTML: every string is text.

`AGENTS.md` is for coding agents, and `.claude/skills/` has punk's skills.
