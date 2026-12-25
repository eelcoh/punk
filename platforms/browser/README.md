# The browser platform

An `Element` + TEA app as a web page ([ADR 0027](../../docs/adr/0027-shared-element-ui-layer.md),
[ADR 0007](../../docs/adr/0007-browser-webassembly.md)). An app sets
`platform = "browser"` in its `punk.toml`; `punk build` writes `build/`:

- `app.wasm`: the app (`main.roc` here) linked with the host;
- `index.html`, `start.mjs`: a page with a strict Content-Security-Policy
  that loads the app (`shim/index.html` with the policy and title filled in
  by `browserPolicy` in `src/punk/project_cli.zig`);
- `_headers`: the same policy as HTTP headers, plus `frame-ancestors`,
  `nosniff`, `no-referrer` and `same-origin`, in the format of Netlify and
  Cloudflare Pages;
- `browser.mjs`, `browser.css`: the fixed DOM shim (`shim/`).

The pieces:

- `*.roc`: the platform's API. `Element`, `Font`, `Background`, `Border`,
  `Events` and `Input` are copies of `platforms/ui/element/`, the same as
  the tui platform's (`test/ui/sync.sh` checks this). `Cmd`, `Sub`, `Clock`
  and `Browser` (keys) are the browser's own.
- `main.roc`: runs `init` and `update` and encodes each view as a frame
  (ADR 0027's wire format, as space-separated words with length-prefixed
  texts). The state between calls stays in wasm memory.
- `host/`: a Rust `no_std` crate with no dependencies, built for wasm32 by
  `host/build.sh` (`sh test/setup.sh` runs it). It exports `punk_init`,
  `punk_step`, `punk_input`, `punk_output_len`, `punk_release`, `punk_live`
  and `punk_abi`, and imports only `env.punk_error`.
- `shim/browser.mjs`: checks the module's imports and exports, validates
  each frame against ADR 0027's bounds, patches the DOM, and sends events
  back. Text goes only into `textContent` and `value`, styles only through
  `style.setProperty`, ids get the prefix `punk-app-`, and handlers are
  only `addEventListener`.

`test/browser.sh` builds `examples/browser-counter`, the injection fixture
`test/browser/hostile`, the reordered list `test/browser/reorder`, and the
conformance fixtures of `test/ui` (inputs, nested-edit, layout) as browser
apps, and checks them in headless Chrome with real key presses
(`test/browser/run.mjs` sends them over the DevTools protocol).

## The spike

Build the example from the repository root with the Zig version in
`build.zig.zon`.

```sh
zig build browser-counter -Doptimize=ReleaseSafe -Dcpu=baseline
python3 -m http.server 8000 --directory zig-out/browser-counter
```

To reuse an installed compiler, run
`PUNK="$(command -v punk)" zig build browser-counter` instead.

Open `http://localhost:8000` and click **Add one**. The host calls `update`
with a JavaScript BigInt, matching the Wasm i64 parameter and result. The
JavaScript adapter owns the event and the displayed state. The Zig host is
part of the spike described in [ADR 0007](../../docs/adr/0007-browser-webassembly.md).
A crash reports its message through the `env.report_error` import before the
failed call ends. The adapter displays the error and disables further events.

For the tutorial's editable examples, follow the
[website build instructions](../../docs/site/README.md). The site build
compares both Wasm paths with native compiled examples.
