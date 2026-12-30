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
- `browser.mjs`, `browser.css`: the fixed DOM shim (`shim/`);
- `fonts.css` and `fonts/`: the files of `[fonts]` in `punk.toml` and their
  `@font-face` rules (`browserFonts` in `src/punk/project_cli.zig`), which
  `index.html` links; the policy's `font-src 'self'` allows them and
  nothing else. `punk.toml` refuses a URL, a path outside the project and a
  family named as one of CSS's own; the build refuses a file that doesn't
  start as the font its extension says, or is over 8 MiB.
- `assets/`: the images under `[assets] dir` in `punk.toml`, by the same
  paths (`browserAssets` in `src/punk/project_cli.zig`), for
  `Element.image` with `src = "assets/..."`. The build refuses a file that
  isn't a `.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`, `.avif` or `.svg`, that
  doesn't start as one, that is over 8 MiB or that has a name with
  characters other than letters, digits, `.`, `-` and `_`; it leaves out
  names that start with `.`. The policy's `img-src` is `'self'` plus the
  origins of `[capabilities.images] allow`, and `start.mjs` gets those and
  `[capabilities.links]` (`allow`, `mailto`) for the shim's URL check
  (`checkUrl` in `shim/browser.mjs`, the same rule as `urlTarget` in
  `src/punk/capabilities.zig`, both tested against
  `src/punk/url_cases.json`; ADR 0027, amendment "links and images").

The pieces:

- `*.roc`: the platform's API. `Element`, `Font`, `Background`, `Border`,
  `Events`, `Input` and `Region` are copies of `platforms/ui/element/`, the same as
  the tui platform's (`test/ui/sync.sh` checks this). `Cmd`, `Sub`, `Clock`,
  `Browser` (keys), `Http`, `RemoteData`, `Nav`, `Storage` and `Clipboard` are the browser's own
  ([ADR 0030](../../docs/adr/0030-browser-effects.md)).
- An HTTP request goes to the shim as a command (kind 5, with an id), and
  the answer comes back as a step (kind 4); `main.roc` keeps what to do
  with each answer by its id. The shim checks the request before `fetch`
  (URL, origin against `allow`, method, headers the Fetch standard
  forbids, a 16 MiB body cap, at most 64 at once), sends it without
  cookies, referrer or cache and with redirects refused, and caps the
  answer at 16 MiB. `punk build` writes the origins of
  `[capabilities.http] allow` into `start.mjs` and the policy's
  `connect-src`.
- `Element.link` and `newTabLink` are `<a>` elements, `Element.image` an
  `<img>`; the shim writes their `href` and `src` as DOM properties, only
  after `checkUrl` passed, and writes the resolved URL. A refused link
  keeps its label without an `href`; a refused image is its description
  as text. Links get `referrerpolicy="no-referrer"` (a new tab also
  `rel="noopener noreferrer"`), images also `loading="lazy"`; the fixture
  `test/browser/links` checks them, and hostile URLs from data, under the
  built page's policy.
- `Input.radio` is a `<div role="radiogroup">` with the browser's own radio
  buttons, each inside its `<label>`. The shim gives each group a name of its
  own, makes it one stop for Tab, moves with the arrows itself (browsers
  differ, and one key must be one message), and after each event shows again
  what the app says is chosen. The fixture is `test/ui/radio`, the same app
  as the terminal's.
- `Region` and `Input.pressed` become a fixed `role`, `aria-level`,
  `aria-label`, `aria-pressed` or `aria-current="step"` (`meaning` in the
  shim), set or taken away in every frame. An element they say nothing about
  goes without, with a warning in the console. The fixture is
  `test/ui/region`, the same app as the terminal's.
- `Nav` sends the page's fragment to the app as a step (kind 5) when the
  app starts to listen (a flag in each step) and after every change, and
  pushes, replaces and goes back as commands (6, 7, 8) with
  `history.pushState`/`replaceState` of a percent-encoded fragment only.
  `Cmd.scrollToTop` and `Cmd.scrollTo` are commands 9 and 10.
- `Viewport` sends the size of the window as a step (kind 6) when the app
  starts to listen (a flag in each step) and after every `resize` event that
  changed it, always from an animation frame.
- `Storage` asks with commands 11 (get) and 12 (set), each with an id
  whose answer comes back as a step (kind 4), and removes with 13. The
  shim keeps the app's keys under `punk:<app name>:` in `localStorage`
  (`%` and `:` in the name percent-encoded, so no prefix starts another)
  (`punk build` writes the prefix into `start.mjs` only with
  `storage = true`; without it nothing is stored), caps a key at 256
  bytes, a value at 64 KiB and the app's total at 1 MiB, and answers
  "unavailable" when the browser refuses.
- `Clipboard` asks with command 15, answered as `Storage` is. The shim calls
  `navigator.clipboard.writeText` during the step of the click that asked for
  it, only with `clipboard = true` (`punk build` writes it into `start.mjs`)
  and only just after a click or a key press.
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

`test/browser.sh` builds `examples/browser-counter`, `examples/tutorial/bookshelf` (served with its `api/` on its own origin and clicked through, with a second visit for its storage), the storage fixture `test/browser/storage`, the clipboard fixture `test/browser/clipboard`, the injection fixture
`test/browser/hostile`, the reordered list `test/browser/reorder`, the HTTP
fixture `test/browser/http`, the routes fixture `test/browser/nav`, and the conformance fixtures of `test/ui`
(inputs, nested-edit, layout) as browser apps, and checks them in headless
Chrome with real key presses (`test/browser/run.mjs` sends them over the
DevTools protocol). `test/browser/server.py` serves them and answers the
HTTP fixture, on the page's origin and on a second one.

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
