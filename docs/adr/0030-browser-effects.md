# ADR 0030: Browser Effects: HTTP as RemoteData, Fragment Routes, Storage, Scroll

- **Status**: Accepted (2026-12-25)
- **Amended**: The size of the window (accepted 2026-12-29, [#604](https://github.com/eelcoh/punk/issues/604)), see [Amendment: the size of the window](#amendment-the-size-of-the-window)
- **Amendment proposed**: Text for the clipboard (2026-12-30, [#610](https://github.com/eelcoh/punk/issues/610)), see [Amendment: text for the clipboard](#amendment-text-for-the-clipboard)
- **Context**: [#363](https://github.com/eelcoh/punk/issues/363) (this ADR), [#297](https://github.com/eelcoh/punk/issues/297) (the browser platform), the voetbalpool port (gap inventory, 2026-12-22)
- **Related**: [ADR 0007](0007-browser-webassembly.md) (the browser platform and its capabilities), [ADR 0027](0027-shared-element-ui-layer.md) (`Element` + TEA, the web injection rules), [ADR 0028](0028-tui-host-commands-and-jobs.md) (typed host commands, with the encoder and decoder written in punk), [ADR 0025](0025-request-needs-and-middleware.md) (platforms don't depend on the `json` package), [ADR 0004](0004-deploy-capability-grants.md) (capabilities derived from the program)

## Context

The `browser` platform (#297) draws an `Element` app and sends events back,
but the app can't do anything else: `Cmd` has only `focus`, `blur` and
`batch`, `Sub` has `onKey` and `Clock.every`, and `punk.toml` refuses
`[capabilities]` for a browser app. The first real app for the platform,
the voetbalpool frontend (Elm, about 24k lines, nearly all elm-ui), needs
four effects:

1. **HTTP requests** for all its data, decoded with JSON decoders.
2. **Routes** from the URL fragment (`#/...`), 14 of them, with a back
   button that works.
3. **Local storage**, for a small counter (how often the install banner was
   shown).
4. **Scroll to top**, on every step of the entry form.

Eelco asked (on #363) that HTTP in punk work the way the
[remotedata](https://package.elm-lang.org/packages/krisajenkins/remotedata/latest/)
package does in Elm: a request's state is one value, `NotAsked`,
`Loading`, `Failure e` or `Success a`, and the view handles each case.

The constraints are the ones the platform already has. The app never
touches the DOM, `fetch` or `localStorage` itself; it returns descriptions
and the fixed shim runs them (as the TUI host runs ADR 0028's commands).
ADR 0027's web rules hold: text is text, no URLs in the view, no
`innerHTML`. ADR 0007 says what the page may reach comes from `punk.toml`,
and the build writes the Content-Security-Policy from it. The platform
doesn't depend on the `json` package (ADR 0025).

## Options considered

### HTTP results

**A. Elm's `Http`: `Result Http.Error a`, RemoteData by hand.** The app
converts each result with `RemoteData.fromResult`. That's what Elm
programs do, and every program writes the same line.

**B. The platform delivers `RemoteData Http.Error a` (chosen).** The
`expect` of a request gives the app a `WebData a`
(`RemoteData Http.Error a`), never `NotAsked` or `Loading`: those two are
states the app sets itself, before it sends a request and while it waits.
The model holds a `WebData a` per piece of data, and the view has one
`case` for the four states. This is the RemoteData way Eelco asked for,
with no conversion step to forget.

**C. A request type that tracks its own state in the platform.** The
platform would keep `Loading` for the app. That hides state the app needs
in its model (and in its tests), so no.

### Routes

**A. Elm's `Browser.application`: `init` gets a `Url`, the app gets
`onUrlRequest` and `onUrlChange`, links are `<a href>`.** That needs URLs
in the view, which ADR 0027 rules out, and path routes need the server to
serve `index.html` for every path.

**B. Fragment routes as a subscription and commands (chosen).**
`Nav.onFragment Route` is a subscription that sends the current fragment
once at the start and again on every change, including the back and
forward buttons. `Nav.push` and `Nav.replace` change it. The app's
`main` record doesn't change, and a static host serves it as it is.

### Where outbound origins are declared

**A. A new browser-only table.**

**B. The server's `[capabilities.http] allow = [...]` (chosen).** It
already exists, the compiler already finds the origins of literal URLs in
`HttpClient` calls and reports a missing one as P501, and the deploy
already reads it. The browser uses the same table with the same rules.

## Decision

### HTTP: `Platform.Http` and `Platform.RemoteData`

```elm
import Platform.Http as Http
import Platform.RemoteData as RemoteData exposing (RemoteData(..), WebData)
import Json.Decode as D

type alias Model =
    { matches : WebData (List Match) }

type Msg
    = GotMatches (WebData (List Match))

init =
    ( { matches = Loading }
    , Http.get
        { url = "https://api.voetbalpool.example/matches"
        , expect = Http.expectJson GotMatches (D.parse (D.list matchDecoder))
        }
    )

view model =
    case model.matches of
        NotAsked -> Element.none
        Loading -> Element.text "Loading…"
        Failure err -> Element.text (Http.errorText err)
        Success matches -> matchList matches
```

- `RemoteData e a = NotAsked | Loading | Failure e | Success a`, with
  `WebData a = RemoteData Http.Error a`. The module has the remotedata
  package's functions under the same names: `map`, `mapError`, `andMap`,
  `succeed`, `withDefault`, `toMaybe`, `fromResult`, `fromMaybe`,
  `isLoading`, `isSuccess`, `isFailure`, `isNotAsked`, `unwrap`, `append`.
  It is pure punk and the same for every platform; the tui and server
  platforms can take the same module later.
- `Http.get { url, expect }`, `Http.post { url, body, expect }` and
  `Http.request { method, headers, url, body, expect, timeout }` return a
  `Cmd msg`. `body` is `Http.emptyBody`, `Http.jsonBody (Str)` or
  `Http.stringBody mime text`. `Http.jsonBody` takes the JSON text from the
  app's own encoder (`E.encode 0 value`), so the platform still doesn't
  depend on `json`, as in ADR 0028.
- `Http.expectJson toMsg decode` takes `decode : Str -> Result a Str`, which
  is `D.parse decoder` from the `json` package. The app's server and its
  browser app share their decoders. `Http.expectString toMsg` and
  `Http.expectWhatever toMsg` (a `WebData {}`) cover the rest.
- `Http.expectStringResponse toMsg toResult` is Elm's, for an app that needs
  the headers or its own error type
  ([#611](https://github.com/eelcoh/punk/issues/611)): `toResult` takes a
  `Http.Response Str` (Elm's cases, with `NotAllowed_` and `BadBody_` as in
  `Http.Error`), and `toMsg` gets a `RemoteData x a`, as the others do. A
  page on another origin only sees the headers that the server names in
  `Access-Control-Expose-Headers`, and a few safe ones.
- `Http.Error = BadUrl Str | NotAllowed Str | Timeout | NetworkError |
  BadStatus Int Str | BadBody Str`. `BadUrl` is a URL that doesn't parse.
  `NotAllowed` is a request the platform refused before sending anything,
  with the reason: an origin that isn't in `allow`, a forbidden header,
  a body over the cap, or too many requests in flight (see below).
  `BadStatus` carries the body, so the app can show a server's error
  message. `Http.errorText` writes a short English sentence for each case.
- A header is `Http.header name value`. The shim refuses the names the
  Fetch standard forbids (its
  [forbidden request-header](https://fetch.spec.whatwg.org/#forbidden-request-header)
  list: `Cookie`, `Host`, `Origin`, `Referer`, `Connection`, the `Proxy-`
  and `Sec-` prefixes and the rest) as `NotAllowed "header Cookie"`,
  before anything is sent, so the docs and the shim name the same list
  instead of the browser dropping a header silently. A bearer token goes
  in `Authorization`.
- The request runs with `credentials: "omit"`, `redirect: "error"`,
  `cache: "no-store"` and `referrerPolicy: "no-referrer"`. The timeout
  defaults to 30 seconds and goes through an `AbortController`.
- `redirect: "error"` means an API that redirects (a trailing slash added,
  `http:` to `https:`, a moved endpoint) fails as `NetworkError`, because
  the browser doesn't say more. The docs say so, with the fix: call the
  final URL. Following redirects would let an allowed origin send the
  request on to one that isn't.
- Caps: a request body over 16 MiB is refused as `NotAllowed "body over
  16 MiB"`, and a response body over 16 MiB is a `BadBody` and is not
  read further. At most 64 requests are in flight at once; one more is
  refused as `NotAllowed "too many requests"`, so a bug in `update` can't
  flood the network.

**Origins.** `[capabilities.http] allow = ["https://api.example.com"]` in
`punk.toml` lists the origins the app may call. Every entry is an exact
origin: a scheme, a host and an optional port, with no path and no
wildcard, normalized as `capabilities.zig` already does for the server, so
the compiler, the shim and the policy compare the same strings. The
scheme is `https:`, except `http://localhost`, `http://127.0.0.1` and
`http://[::1]` (with any port) for development; any other `http:` origin
is an error in `punk.toml`. `"self"` stands for the page's own origin (a
relative URL such as `"/api/matches"`). It is valid only for a browser
app (a server's `allow` with `"self"` is an error, since a server has no
origin of its own), and it becomes `'self'` in the policy and
`location.origin` in the shim. The list is checked three times:

1. **The compiler** finds the origin of every literal URL in an `Http`
   call, as it does for the server's `HttpClient` today, and reports one
   that isn't in `allow` as P501. `capabilities.json` lists them.
2. **The shim** checks every request's origin against `allow` before it
   calls `fetch`. A URL the app builds at run time is checked there, and a
   miss is `Failure (NotAllowed origin)`.
3. **The page's policy**: `connect-src` is `'self'` plus each origin in
   `allow`, in `index.html` and in `build/_headers`. Even a bug in the shim
   can't reach another origin.

**On the wire.** An `Http` command reaches the shim as a host command of
its own kind with the request's fields, as length-prefixed texts in the
step format of #297, and an id. The app's `expect` stays in the wasm
state, keyed by that id. The reply is a new step kind, carrying the id,
the outcome (`ok`, `bad_url`, `not_allowed`, `timeout`, `network`,
`bad_status`, `bad_body`), the status and the body text. `main.roc` runs
the decoder and turns the result into a `WebData a` for `toMsg`. A reply
for an id the state doesn't hold (an app that started again) is dropped.

### Routes: `Platform.Nav`

```elm
subscriptions _ =
    Nav.onFragment Route        -- "/matches/12" for #/matches/12

update msg model =
    case msg of
        Route fragment -> ({ model | page = parseRoute fragment }, Cmd.none)
        Open match -> (model, Nav.push ("/matches/" ++ String.fromInt match.id))
```

- `Nav.onFragment : (Str -> msg) -> Sub msg` sends the fragment, without
  its `#` and percent-decoded, when the subscription becomes active, and
  again after every change while it is active: `Nav.push`, `Nav.replace`,
  the back and forward buttons, and a fragment the person types. "Becomes
  active" follows TEA: the first time `subscriptions` returns it (at the
  start, for most apps), and again whenever it comes back after
  `subscriptions` stopped returning it, so an app that listens only on
  some pages still learns the current route. It doesn't send again while
  `subscriptions` keeps returning it. Two `onFragment` subscriptions both
  get every fragment, as two `Clock.every` both tick.
- `Nav.push : Str -> Cmd msg` adds a history entry, and `Nav.replace`
  replaces the current one. Both take the fragment without `#`. The shim
  percent-encodes every character outside RFC 3986's fragment set and
  calls `history.pushState` or `replaceState` with only a fragment, so the
  page can never leave its own document. `Nav.back : Cmd msg` is
  `history.back()`.
- Parsing a fragment into a route is the app's own code (a `case` on
  `String.split "/" fragment`). A route parser module can come later,
  without a platform change.
- Path routes (`/matches/12` without `#`) are out of scope: they need
  every static host configured to serve `index.html` for unknown paths.
- Links stay buttons. ADR 0027 keeps URLs out of the view, so there is no
  `<a href>`; a button that runs `Nav.push` is the link. (A fragment-only
  `Element.link` that opens in a new tab is a possible later amendment.)

### Storage: `Platform.Storage`

```elm
init = ( model, Storage.get "banner-count" GotCount )

update msg model =
    case msg of
        GotCount (Just text) -> ...
        GotCount Nothing -> ...
        BannerShown -> (model, Storage.set "banner-count" (String.fromInt n) Saved)
```

- `Storage.get : Str -> (Maybe Str -> msg) -> Cmd msg` answers `Nothing`
  both for a key that isn't there and for storage the browser refuses
  (private mode, storage turned off). That keeps `get` small, as Elm's
  APIs are, and an app that needs to know whether storage works finds
  out from `set`. The docs say so.
- `Storage.set : Str -> Str -> (Result {} Storage.Error -> msg) -> Cmd msg`,
  and `Storage.remove : Str -> Cmd msg`. Values are text; structure goes
  through JSON, as elsewhere.
- `[capabilities] storage = true` in `punk.toml` allows it (P501 without
  it). The shim keeps the app's keys under the prefix `punk:<app name>:`,
  so two punk apps on one origin don't see each other's keys.
- Caps: a key is at most 256 bytes, a value at most 64 KiB, and all of an
  app's keys and values together at most 1 MiB. A `set` past a cap, or a
  browser that refuses storage (private mode, quota), is
  `Err (Storage.TooLarge)` or `Err (Storage.Unavailable)`, and nothing is
  written.
- Storage is the page's `localStorage`: no `sessionStorage`, IndexedDB or
  cookies in this ADR.

### Scroll

`Cmd.scrollToTop : Cmd msg` scrolls the page to the top, and
`Cmd.scrollTo : Str -> Cmd msg` scrolls the element with that
`Element.id` into view, as `Element.inView` does for a frame. Neither
needs a capability. On the tui platform both are no-ops for now.

### `punk.toml` for a browser app

A browser app may have `[capabilities] storage = true` and
`[capabilities.http] allow = [...]`. Every other capability stays an
error with the message it has now. `[limits]` stays an error: request
limits are a server concept.

### Deviations from Elm

Elm programmers will find `Http`, `Browser.Navigation` and RemoteData
close to what they know, with these differences, which llms.txt and the
skill point to:

- An `expect` delivers `WebData a` (`RemoteData Http.Error a`), not
  `Result Http.Error a`.
- `Http.expectJson` takes `Str -> Result a Str` (`D.parse decoder`), not a
  `Decoder`, because the platform doesn't depend on the `json` package.
- `Http.Error` adds `NotAllowed Str` (refused by the platform before
  sending), and `BadStatus` carries the response body.
- Redirects are not followed (`NetworkError`).
- Routes are fragments only, through `Nav.onFragment` and `Nav.push`,
  instead of `Browser.application`'s `Url`, `onUrlRequest` and links.
- Storage is a platform module, behind a capability; Elm has it only
  through ports.

### Tests

Every effect gets a headless check in `test/browser.sh`, against a small
local server the script starts: an HTTP fixture with JSON, a slow
endpoint (timeout), a 500 with a body (`BadStatus`), a body that fails
the decoder (`BadBody`), a request to an origin outside `allow` (refused
by the shim, never sent, and also blocked by the policy when the shim is
bypassed), fragment routes with the back and forward buttons, storage with
its caps and its prefix, and scroll. A test page with the generated policy
checks that the declared origins work and the others don't.

## Consequences

- A browser app can load and save its data, have routes and a back
  button, remember small things and scroll. That covers the voetbalpool
  frontend's four gaps.
- HTTP in punk is RemoteData from the start: models hold `WebData a`, and
  the view's `case` makes every state visible.
- One place says where the app may connect: `[capabilities.http]`. The
  compiler, the shim and the browser's policy enforce it each on their own.
- The `main` record and the `Element` layer don't change, and neither do
  ADR 0027's web rules.
- `Platform.RemoteData` is pure and could move to a package or to all
  platforms later.
- Not in this ADR: path routes, `<a href>` links, cookies and other
  credentials, WebSockets, service workers and install prompts, file
  upload and download, and the clipboard (writing to it: see the
  [amendment](#amendment-text-for-the-clipboard)). Each would be its own
  decision.

## Implementation steps

After #297 is merged and this ADR is accepted:

1. `Platform.RemoteData` and `Platform.Http`, the wire, the shim's
   `fetch` with its checks, `[capabilities.http]` for browser apps with
   P501 and `connect-src`, and their headless tests.
2. `Platform.Nav` and the scroll commands, with tests.
3. `Platform.Storage`, `storage = true`, its caps and tests.
4. An example app that uses all four (a small list with detail routes,
   loaded over HTTP), a tutorial page, the skill `punk-browser-app` and
   llms.txt.

## Amendment: the size of the window

- **Status**: Accepted 2026-12-29 by Eelco ([#604](https://github.com/eelcoh/punk/issues/604), [#623](https://github.com/eelcoh/punk/pull/623))

### Problem

An app can't know how wide the page is, so it can't show something else on a
phone. `Element` has no media queries, as in elm-ui, where an app does this
with `Browser.Dom.getViewport` and `Browser.Events.onResize`. The bracket of
the voetbalpool has three columns: on a phone there is room for `NED`, on a
desktop for `Nederland`.

### Decision

```elm
import Platform.Viewport as Viewport

type Msg
    = Resized { width : Int, height : Int }

subscriptions _ =
    Viewport.onResize Resized

view model =
    if model.width < 600 then viewPhone model else viewWide model
```

- `Viewport.onResize : ({ width : Int, height : Int } -> msg) -> Sub msg`
  follows the rule of `Nav.onFragment`: a message when the subscription
  becomes active, and one after every change while it is. So there is no
  separate task for the first size, and no app that forgets to ask.
- **The size is in CSS pixels, without the scroll bar** (`clientWidth` and
  `clientHeight` of the document), as in Elm's `getViewport`. Elm's
  `onResize` uses `innerWidth`; punk has one measure for both. On a phone
  `innerHeight` also changes each time the address bar slides in or out,
  and `clientHeight` usually doesn't.
- **The first message comes before the browser paints.** It is delivered in
  the animation frame after the app's first view. `init` still needs some
  size, but nobody sees that view.
- **At most one message per animation frame**, with the size as it is then.
  The same size again gives no message.
- **Only a change of the window counts**, as in Elm. A scroll bar that
  comes or goes sends nothing. Otherwise a layout that needs a scroll bar
  only when it is wide would lose the width, become narrow, lose the scroll
  bar, become wide, and so on for ever. A size can therefore be a scroll
  bar too wide. It is for choosing a layout; `Element.fill` is for filling
  one.
- **No capability.** A page sees its own size already, and nothing leaves
  it.

### Not now

- `Element.classifyDevice` of elm-ui, a pure function from a size to `Phone`,
  `Tablet`, `Desktop` or `BigDesktop`. It can be added without a change here.
  Until then an app compares the width.
- The terminal. The same subscription could give its columns times 8 and its
  rows times 16, the units `Element` uses there.

## Amendment: text for the clipboard

- **Status**: Proposed 2026-12-30 ([#610](https://github.com/eelcoh/punk/issues/610))

### Problem

An app can't put text on the clipboard. After someone hands in a form, the
voetbalpool shows a personal link once and asks them to keep it. On a phone,
selecting a link of 130 characters by hand goes wrong easily, so people expect
a "Copy" button there. Elm has no package for it; an app uses a port.

### Decision

```elm
import Platform.Clipboard as Clipboard

type Msg
    = Copy
    | Copied (Result {} Clipboard.Error)

update msg model =
    case msg of
        Copy -> (model, Clipboard.write Copied model.link)
        Copied (Ok _) -> ({ model | note = "Copied" }, Cmd.none)
        Copied (Err Clipboard.Unavailable) -> ({ model | note = "Select the link to copy it" }, Cmd.none)
```

```toml
[capabilities]
clipboard = true
```

- `Clipboard.write : (Result {} Clipboard.Error -> msg) -> Str -> Cmd msg`.
  The message comes first and the text last, as in Elm's `Task.attempt` and
  this ADR's `Http.expectJson`, so that `link |> Clipboard.write Copied`
  works. (`Storage.set` has its message last.)
- **The answer always comes**: `Ok {}` when the text is on the clipboard,
  else `Err Clipboard.Unavailable`. Browsers don't say why they refuse, and
  the app would do the same for every reason: let the person select the text.
- **Only just after a click or a key press.** The shim asks the browser
  during the step of the click that caused the command, because Safari
  refuses it any later. Chrome also allows it without a click; the shim then
  answers `Unavailable` itself, so a page can't replace what someone copied
  while they only look at it. For the app this means: write in the `update`
  for the click, not after the answer to a request.
- It is also `Unavailable` on a page that isn't secure (`https:` or
  localhost), and when the page doesn't have the focus.
- **A capability**, `clipboard = true`, for a browser app only. A use without
  it is P501, `.punk/capabilities.json` records it, and the shim refuses to
  write without it. Writing replaces what someone had copied, which is
  reason enough to have a person approve it in review.
- **Text only, and no limit on its size.** The app already holds the text.

### Not now

- **Reading the clipboard.** A page that reads it can see a password. A
  person can always paste into an input.
- Pictures and formatted text. No app needs them yet.
- The terminal. It could offer the same function through the escape sequence
  OSC 52, which not every terminal supports.
