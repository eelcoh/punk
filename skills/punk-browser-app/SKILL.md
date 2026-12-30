---
name: punk-browser-app
description: Use when building a web page in punk: the "browser" platform, an Element + TEA app (init, update, view, subscriptions) built as WebAssembly and drawn into the DOM by a fixed shim. Also when moving an elm-ui page or a punk tui screen to the browser.
---

# Build a browser app

A browser app is the same `Element` + TEA app as a tui app
([ADR 0027](../../docs/adr/0027-shared-element-ui-layer.md)): `init`,
`update`, `view : Model -> Element Msg` and `subscriptions`.
`examples/browser-counter` is the smallest one, and
`examples/tutorial/bookshelf` the model for an app with data: a list loaded
over HTTP, a page per item at `#/books/3`, ticks kept in storage
(tutorial page "A web page that loads data"). `test/browser.sh` runs both in
headless Chrome.

## Steps

1. **Start.** `punk new browser <name>` (a small form), or a `punk.toml`
   with `[app]`, `name` and `platform = "browser"`,
   and `src/Main.punk` with `module Main exposing (Model, Msg, main)` and
   `main = { init = init, update = update, view = view, subscriptions = subscriptions }`.
   Import what you use with `as`: `import Platform.Element as Element`,
   `Platform.Font`, `Background`, `Border`, `Events`, `Input`, `Region`, `Cmd`, `Sub`.
2. **Domain first.** Keep the model and its rules in modules that know
   nothing about the platform, with `expect`s, so a tui or cli app can
   share them.
3. **View.** Lay out with `row`, `column`, `el`, `paragraph`, `width`,
   `height`, `padding`, `spacing` and `align*`, as in elm-ui, and
   `wrappedRow` for chips or buttons that go on in a new line. The look is
   elm-ui's too: `Element.rgba`, `Element.alpha`, `Element.pointer` on what
   is clickable, `Element.clip`, `Border.widthEach`, `Border.dashed`,
   `Border.shadow`/`glow`, `Font.medium` and the other weights,
   `Font.letterSpacing`, and `Element.mouseOver`/`focused`/`mouseDown`
   with decorations (colours, shadows, alpha, font weight). Unlike
   elm-ui, `focused` also applies while something inside the element has
   focus (CSS `:focus-within`), so it works on a row around an input. There is no CSS: what elm-ui can't say, the page
   can't either. Use
   `Input.button`, `Input.text`, `Input.checkbox` and `Input.radio` for controls: they
   become real `<button>`, `<input>` and `<label for>` elements, so the
   keyboard and screen readers work. `Input.multiline` is a `<textarea>`,
   `Input.currentPassword` and `Input.newPassword` are password fields the
   browser's password manager knows (with `show` to reveal them), and
   `Input.numeric` (or `Input.decimal`) on an `Input.text` gives a phone
   its keyboard of digits; the number is still text, so parse it with
   `String.toInt`. Give each control a label;
   `Input.labelHidden "..."` when it must not show.
   For screen readers, put `Region.mainContent` on the column with the
   content, `Region.navigation` on a row of links, and `Region.heading 1`
   (to 6) on the `Element.el` of each heading; the size is still yours
   (`Font.size`). A button that is on or off has `Input.pressed model.bold`
   and a label that stays the same, a button with only an icon has
   `Region.description "Close"`, and the link to the current step
   `Region.current`. None of these change the look.
4. **Ids.** `Element.id "save"` is `punk-app-save` in the DOM; only
   `[A-Za-z0-9_-]` is kept. `Cmd.focus "save"` and tests use the short name.
   Give the items of a list that changes order an id each: an item with
   an id keeps its DOM element, and its focus, when it moves.
5. **Dialogs.** `Element.inFront` with a button or input in it is a
   dialog, as in the terminal: focus goes in, Tab stays in, the page
   behind is inert, and focus returns when it closes. Close it from
   `Sub.onKey` (`Esc`) and from its buttons.
6. **No escape hatch.** There is no HTML, no inline style or script:
   every string is text. Don't build markup in a `Str`. The only URLs are
   those of links and images (step 12), which punk.toml lists.
7. **HTTP.** `import Platform.Http as Http` and
   `import Platform.RemoteData as RemoteData exposing (RemoteData(..), WebData)`
   ([ADR 0030](../../docs/adr/0030-browser-effects.md)). Keep a
   `WebData a` in the model per piece of data, set it to `Loading` when you
   send, and `case` on all four states in the view:
   `Http.get { url = "/api/items", expect = Http.expectJson GotItems (D.parse decoder) }`.
   `Http.post` and `Http.request` (method, headers, body, timeout) work the
   same; `Http.errorText err` is a sentence to show. `Http.expectStringResponse`
   gives the whole answer, with its headers (`Retry-After`). List every origin the
   page calls under `[capabilities.http] allow = ["self", "https://api.example.com"]`
   (`"self"` is the page's own; `http:` only for localhost). Not in Elm:
   the answer is `WebData a`, not a `Result`; `expectJson` takes
   `D.parse decoder`; `Http.NotAllowed` is a request the page refused
   before sending (an origin not in `allow`, a `Cookie` or other header
   the browser forbids, more than 64 at once); redirects fail as
   `NetworkError`, so call the final URL. No `[limits]`; the only other
   capabilities are storage and the clipboard (step 9) and the clock (step 8).
8. **Routes.** `import Platform.Nav as Nav`. Subscribe with
   `Nav.onFragment Route`: the app gets the fragment (`"/matches/12"` for
   `#/matches/12`, decoded) at the start and after every change, the back
   button included. Parse it with your own `case` on
   `String.split "/" fragment`, keep the page in the model, and go
   somewhere with `Element.link [] { url = "#/matches/12", label = ... }`
   or, from `update`, `Nav.push "/matches/12"`,
   `Nav.replace` or `Nav.back`. `Cmd.scrollToTop` and
   `Cmd.scrollTo "id"` scroll. `Cmd.focus`, `Cmd.blur`, `Sub.onKey` and
   `Clock.every` are the rest of the platform. For times on the wall
   (a match at 20:45), ask `Time.here GotZone` in `init`, keep the
   `Time.Zone` in the model, and show `Time.toHour zone posix` and so on;
   the zone knows summer time. Both need `clock = true` under
   `[capabilities]`. Weekday and month names are yours, in the page's
   language: a `case` on `Time.Mon` ... and `Time.Jan` ....
   **Phone and desktop.** `import Platform.Viewport as Viewport`, subscribe
   with `Viewport.onResize Resized` (`Resized { width : Int, height : Int }`),
   keep the width in the model and choose in the view:
   `if model.width < 600 then ...`. The first size comes before the page is
   shown. There are no media queries.
9. **Storage.** `import Platform.Storage as Storage` and
   `storage = true` under `[capabilities]`. `Storage.get "key" Got` gives
   `Got (Maybe Str)` (`Nothing` also when the browser stores nothing),
   `Storage.set "key" text Saved` gives `Saved (Result {} Storage.Error)`
   (`TooLarge` past a 256-byte key, a 64 KiB value or 1 MiB in all;
   `Unavailable` when the browser refuses), `Storage.remove "key"` answers
   nothing. Values are text: store JSON with `E.encode 0` and decode it
   with `D.parse` when it comes back, and treat what comes back as input
   that may be old or wrong.
   **A "Copy" button.** `import Platform.Clipboard as Clipboard` and
   `clipboard = true`. Return `Clipboard.write Copied text` from the
   `update` for the click itself, not after a request: the browser refuses
   it later. `Copied (Result {} Clipboard.Error)` says if it worked; for
   `Err Clipboard.Unavailable` have the text on the page to select. An app
   can't read the clipboard.
10. **Markdown.** For text with formatting (help, notes), add
   `Markdown = "markdown"` under `[packages]`, `Markdown.parse` the text,
   and `Renderer.render renderer blocks` with a renderer record that says
   how each block and run looks as an `Element` (see
   `examples/markdown-preview`). Never build markup from text: there is
   no HTML, and Markdown's HTML stays text.
11. **Fonts.** The page's own fonts are files in the project (download
   them; a URL is refused), one line each under `[fonts]` in `punk.toml`:
   `"fonts/Inter.woff2" = { family = "Inter" }`, with `weight = 700` or
   `style = "italic"` for a file that is that face. Use them with
   `Font.family ["Inter", "sans-serif"]`. Check the font's licence allows
   shipping it with a web page.
12. **Links and images.** As in elm-ui:
   `Element.link [] { url = "#/teams/3", label = Element.text "Team" }`,
   `Element.newTabLink` for a new tab, and
   `Element.image [Element.width (Element.px 24)] { src = "assets/flags/nl.svg", description = "Netherlands" }`
   (`description = ""` for a decorative image). A link may go to a
   fragment route, to a page of the app's own site (`/help`: a full page
   load, which the static host must serve), to `mailto:` with
   `mailto = true`, and to an `https://` site whose origin is under
   `[capabilities.links] allow = ["https://en.wikipedia.org"]`. Prefer
   fragment routes for the app's own screens. An image is a file of the
   folder `[assets] dir = "assets"` (`punk build` copies it to
   `build/assets/`; png, jpeg, gif, webp, avif or svg, at most 8 MiB, names
   of letters, digits, `.`, `-`, `_`), written `assets/...` without a `/`
   in front, or an `https://` URL whose origin is under
   `[capabilities.images] allow`. A literal URL outside these is P501; a
   URL from data that isn't allowed leaves the link as its label and the
   image as its description, with a warning in the console. Use
   `Input.button` for actions: a link only navigates.
13. **Build and serve.** `punk build` writes `build/` (`app.wasm`,
   `index.html` with a strict Content-Security-Policy whose `connect-src`
   is `allow`, `_headers` with the same policy as HTTP headers, `start.mjs`, `browser.mjs`, `browser.css`,
   `fonts.css` and `fonts/`, and `assets/`; `img-src` is `'self'` plus
   the image origins).
   Serve it as static files, e.g. `python3 -m http.server --directory build`;
   a host that reads `_headers` (Netlify, Cloudflare Pages) sends the
   headers, any other server should send them too. `punk test` runs the
   `expect`s; there is no `punk run`.
14. **Check** with `punk fmt`, `punk check --json src/Main.punk` and
   `punk test`, then click through the page.

## Limits

Not yet in the browser: `Element.Region`, mouse-only events, path routes,
inline SVG. Report a missing feature as an issue rather than
working around it with JavaScript.
