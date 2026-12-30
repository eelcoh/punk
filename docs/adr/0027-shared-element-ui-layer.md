# ADR 0027: One elm-ui-Style UI Layer (`Element` + TEA) for the TUI and the Web

- **Status**: Accepted (2026-12-19)
- **Amended**: Nearby elements and overlays (accepted 2026-12-20, [#326](https://github.com/eelcoh/punk/issues/326)), see [Amendment: nearby elements and overlays](#amendment-nearby-elements-and-overlays); links and images (accepted 2026-12-25, [#364](https://github.com/eelcoh/punk/issues/364)), see [Amendment: links and images](#amendment-links-and-images)
- **Amended**: Accessible choices, toggle state and regions (accepted 2026-12-30, [#606](https://github.com/eelcoh/punk/issues/606)), see [amendment](#amendment-accessible-choices-toggle-state-and-regions).
- **Context**: [#293](https://github.com/eelcoh/punk/issues/293) (this ADR), the TUI round ([#226](https://github.com/eelcoh/punk/issues/226)), the web platform ([#287](https://github.com/eelcoh/punk/issues/287), web renderer [#297](https://github.com/eelcoh/punk/issues/297)), [ADR 0007](0007-browser-webassembly.md) (WebAssembly in the browser), [ADR 0023](0023-ambit-roc-platforms.md) (ambit as the base of the platforms)

## Context

punk has one UI platform today: `tui`. Its `view` returns a `View`
(`platforms/tui/View.roc`). That is a small tree of paragraphs, a list with a
highlighted line, columns, rows, fixed sizes and titled frames. `View.to_host`
sends the tree to the Rust host as a line-based text format, and the host
draws it with ratatui. A `View` carries no messages. Every key arrives through
`Sub.onKey`, so the app has to work out focus, selection and text editing
itself, in `update`.

For the web, Eelco decided (on #287, 2026-12-18) that punk has **no HTML in
the language**. Apps describe their UI only as elm-ui-style `Element` values,
and a small, fixed shim owned by the platform applies them to the DOM
(option A, not a canvas). On 2026-12-19 he decided that this `Element` layer
is **shared with the TUI**, and that **the TUI is the first renderer**.

So one UI model has to work on two very different screens:

- a terminal: a grid of cells, 16 or 256 colours or truecolor, one font size,
  keyboard first, no mouse in ambit's tui API today;
- a browser: pixels, fonts, mouse and touch, IME, accessibility, and CSS
  layout that the app can't run itself (text size depends on the font).

Constraints:

- **Elm first.** The model is a design port of
  [elm-ui](https://github.com/mdgriffith/elm-ui) (Matthew Griffith, BSD-3).
  We port its concepts (layout as rows and columns, `fill`/`shrink`, no
  margins or CSS), write our own code, and credit elm-ui in the docs.
- **No runtime failures from the UI.** A renderer that can't do something
  degrades predictably. It never fails at runtime and never makes the host
  fail. That is already true of today's host: "the app can't make the host
  fail".
- **ambit stays a backend** ([ADR 0023](0023-ambit-roc-platforms.md)). No
  change to ambit's core API. Nothing in roc-lang/roc. Roc-specific code stays
  in platform `.roc` files and `src/punk/roc/`.

## Options considered

### Where the shared layout runs

**A. One layout engine that computes absolute boxes for every renderer.**
The Direction on #293 asked for this. It works for the TUI, where every
glyph is one cell. For the web, the engine would need the browser's font
metrics to wrap text. Wasm can't measure text without the DOM, so the shim
would have to measure every text node and send sizes back, which costs one
round trip per frame. We would also be rebuilding what CSS flexbox already
does well (wrapping, IME, zoom, right-to-left text).

**B. One layout *specification*, two implementations, one shared test suite
(chosen).** The rules for `fill`, `shrink`, `px`, `fillPortion`, min/max,
padding, spacing and alignment are written down once (in this layer's docs).
The TUI host implements them in a Rust layout pass over cells. The web shim
maps them to CSS flexbox, as elm-ui itself does. A shared conformance suite
renders the same `Element` trees in both and checks the same relations, for
example: "the `fill` child takes the rest", "spacing 16 is between the
children, not around them", "`centerX` is centred". The two renderers then
agree on meaning, not on pixel values.

### Units

**A. `px n` is `n` cells in the TUI.** This is simple, but an app written for
the web (`padding 20`) becomes unusable in a terminal.

**B. `px n` is `n` CSS pixels on the web, and a cell is 8 px wide and 16 px
high in the TUI (chosen).** Horizontal lengths divide by 8 and vertical ones
by 16. Rounding is half up, and any non-zero length is at least one cell. So
`padding 8` is one column at the sides and one row at the top and bottom, and
`spacing 16` in a `column` is one empty row. One app looks reasonable on
both.

**C. A separate unit (`cells`) next to `px`.** This makes every app choose its
screen, which defeats sharing.

### Where the `Element` code lives

**A. A punk package (`eelcoh/punk-ui`), like `json`.** A package has its own
version, but the wire format must match the platform's renderer exactly. A
user could pin a package version that the platform can't read.

**B. In each UI platform, from one source (chosen).** The `Element` modules
are written once in `platforms/ui/` and copied into every UI platform
(`tui` now, `browser` later) when it is built and packaged. CI checks that the
copies are identical. The layer's version is the platform's version, so the
wire format always matches.

### An `Html` escape hatch

**A. None (recommended).** `Element` is the only UI API. What it lacks gets
added to `Element`, with a defined degradation in the TUI.
**B. A narrow, audited `Element.html` for the web only.** This breaks the
shared model (it can't render in a TUI) and brings back what #287 removed.

## Decision

### The model

`view : Model -> Element Msg`. An `Element msg` is a value, and so is an
`Attribute msg`. Both carry the messages their events produce, so the app
gets `Msg`s and not raw keys. The modules follow elm-ui's names:

| Module | Contents (v1) |
|--------|---------------|
| `Element` | `el`, `row`, `column`, `paragraph`, `text`, `none`, `map`; `width`, `height` with `fill`, `shrink`, `px n`, `fillPortion n`, `minimum n`, `maximum n`; `padding`, `paddingXY`, `paddingEach`, `spacing`, `spacingXY`; `alignLeft`/`centerX`/`alignRight`, `alignTop`/`centerY`/`alignBottom`; `scrollbarY`; `rgb`, `rgb255`; `id name`; `inView` |
| `Font` | `bold`, `italic`, `underline`, `strike`, `color`, `size n`, `family [...]`, `alignLeft`/`center`/`alignRight` |
| `Background` | `color` |
| `Border` | `width n`, `color`, `rounded n`, `title "Books"` |
| `Events` | `onClick msg`, `onKey (Key -> Maybe msg)`, `onFocus msg`, `onLoseFocus msg` |
| `Input` | `button`, `text`, `checkbox`, `labelLeft`/`labelRight`/`labelAbove`/`labelHidden`, `placeholder`, `defaultCheckbox` |

There are two punk additions to elm-ui, and both render on both screens:

- `Border.title "Books"` puts a title on a framed element. Terminal UIs use
  this all the time. The web shows it as a legend in the top border.
- `inView` marks the element that its nearest `scrollbarY` ancestor keeps
  in sight. It replaces today's `View.list selected`: the model keeps the
  selection, and the view highlights that row and marks it `inView`. On the
  web this is `scrollIntoView({block: "nearest"})`.

There is one deliberate deviation from elm-ui. A plain `text` inside a `fill`
parent wraps at the parent's width. In elm-ui only `paragraph` wraps, and a
long `text` overflows. A terminal is narrow and has no horizontal scrolling,
so overflow there means lost text. Porters from Elm should know this:
`paragraph` still wraps several pieces of text as one flow, and a `text` in a
`shrink` parent is still cut with `…`.

`Element` has no terminal or browser type in it. Colours are `rgb`. Keys are
one platform-neutral `Key` type (today's `Tui.Key`, moved into `Element`).

### What each renderer does with an attribute

Rule: **degrade predictably, never fail at runtime.** A compile-time check is
reserved for something that can't work on any renderer. v1 has no such case.

| Attribute | TUI | Web |
|-----------|-----|-----|
| `px n` lengths, padding, spacing | `n / 8` columns, `n / 16` rows, rounded half up, at least 1 when `n > 0` | CSS pixels |
| `fill`, `shrink`, `fillPortion`, min/max | the shared rules, in cells | flexbox, per the same rules |
| `Font.size`, `Font.family` | ignored (one font) | as given; a family is generic or one of the app's `[fonts]` ([ADR 0007](0007-browser-webassembly.md)) |
| `Font.hairline` … `Font.heavy` (weights) | `semiBold` (600) and up bold, lighter plain | the CSS weight |
| `Font.letterSpacing`, `Font.wordSpacing`, `Element.alpha`, `Element.pointer`, `Border.shadow`/`innerShadow`/`glow`/`innerGlow` | ignored | as given |
| colours with alpha (`rgba`) | alpha 0 is no colour, any other alpha opaque | as given |
| `Border.widthEach`, `Border.widthXY` | a line on each side of width 1 or more, corners where two sides meet | per side |
| `Border.dashed`, `Border.dotted` | dashed (`┄┆`) and dotted (`┈┊`) box characters | as given |
| `Element.clip`, `clipX`, `clipY` | what doesn't fit is cut (as everywhere in the cell grid) | `overflow: hidden` |
| `wrappedRow` | the shared rules: children keep their width and go on in a new line where the row is full | flexbox with `flex-wrap` |
| `Element.focused [...]` | its decorations replace the reversed focus while the element or something in it has focus | the same, as `:focus-within` |
| `Element.mouseOver`, `Element.mouseDown` | ignored (no mouse yet) | `:hover`, `:active` |
| `Font.bold`/`italic`/`underline`/`strike` | the terminal attribute if it has it, else ignored | as given |
| `rgb` colours | truecolor if the terminal reports it, else the nearest of 256, else of the 16 | as given |
| `Border.width n` | a one-cell box-drawing frame for any `n >= 1` | `n` px |
| `Border.rounded n` | rounded corners (`╭╮╰╯`) when `n > 0` | `n` px radius |
| `Border.title` | the title in the top border, as ratatui's `Block` | a legend in the top border |
| `scrollbarY` + `inView` | scrolls only when the `inView` child would leave the area, as `View.list` does today | native scrolling, `scrollIntoView` |
| `Events.onClick` | Enter or Space on the focused element (mouse later, see below) | click, and Enter/Space when focused |
| `Input.text` | an editable line; the host owns cursor and selection, as the DOM does | `<input>` |
| `Input.checkbox` | `[x]` / `[ ]` | checkbox |
| focus | focused element drawn reversed | focus outline |

### Layout

The rules come from elm-ui. In a `row` (or `column`), `px` and `shrink`
children get their size first. `fill` children share what is left in
proportion to their portions, within their min/max. `spacing` goes only
between children. `padding` is inside the element. An element without a
width is `shrink`, except a `paragraph` or a text in a `fill` parent, which
wrap. Alignment places a child in the space its parent gives it. Text wraps
at word boundaries in a `paragraph` and is cut with `…` elsewhere.

The TUI host implements these rules in a layout pass in Rust
(`platforms/ui/layout`, also used by the conformance suite). It computes
boxes in cells, and then draws them. The web shim implements them with CSS
flexbox. On the web, `height fill` along an unbounded vertical chain from the
root means at least the window height and grows with its content
(`flex: <portion> 0 auto`). Only a chain that leads to a `height fill` +
`scrollbarY` descendant keeps the window height so the scroll box is bounded;
a `scrollbarY` with its own bound (`px`, `maximum`) does not bound its
ancestors. The TUI keeps the screen height (a terminal has no page scroll),
so this difference is deliberate. The conformance suite (`test/ui/`) renders
shared fixtures in both and checks the same relations. Pixel values are not
compared.

### The Elm Architecture

The app shape stays as it is in the TUI today, and the browser gets the same:

```elm
main =
    { init = init, update = update, view = view, subscriptions = subscriptions }

init : (Model, Cmd Msg)
update : Msg -> Model -> (Model, Cmd Msg)
view : Model -> Element Msg
subscriptions : Model -> Sub Msg
```

`Cmd` and `Sub` stay platform modules: `File` and `Cmd.quit` exist only in
the TUI, and `fetch` only on the web. Global keys stay a subscription
(`Sub.onKey`). Element events produce messages through the view.

### Focus and keyboard

Focus belongs to the platform, as in a browser:

- Focusable elements are inputs, and elements with `onClick` or `onKey`.
- `Tab`/`BackTab` move through them in tree order. On the web that is DOM
  order, which is the same order.
- A focused element is identified by its `id` if it has one, otherwise by its
  path in the tree. So focus survives a re-render as long as the element
  stays. If it disappears, focus moves to the nearest focusable element
  before it.
- `Cmd.focus "search"` and `Cmd.blur` move focus from `update`, as Elm's
  `Browser.Dom.focus` does.
- **Key routing:** first the focused input (text editing; Enter or Space on a
  button; Space on a checkbox), then `Events.onKey` on the focused element
  and its ancestors, nearest first, and last `Sub.onKey`. A key used by one
  stage doesn't reach the next. `Tab`/`BackTab` are taken by focus unless an
  `onKey` handler uses them.

Mouse input in the TUI needs a `Mouse` event in ambit's tui API. That would
be an additive ambit change, and needs its own decision. Until then
`onClick` works through focus and Enter/Space.

### Wire format

A view crosses the host boundary as typed data, not text. It is one frame
record (`{ frame, version, nodes, handlers }`) of Roc values that the host reads
through the existing ABI, as the server host reads `Request` and `Response`:

- `frame`: a counter that grows with every frame the app sends.
- `version`: the format's major version, so a host refuses a frame it
  doesn't know instead of misdrawing it (it then shows an error line in the
  TUI and an error box on the web).
- `nodes`: a flat list in tree order. Each node has a kind, a child count,
  its attributes (tagged values) and its text.
- `handlers`: event attributes don't send the `msg` itself. Each one has an
  index into a handler table. The host reports `(frame, handler index,
  payload)`, for example the new text of an `Input.text`.

The handler table lives in the platform's own TEA state on the Roc side,
next to the model. Today's TUI `main.roc` already keeps its state that way:
the host holds it as an opaque `Box(State)` and passes it back with every
call, and the list of `Cmd`s waiting for an answer is kept there too. Every
step stores the new frame's counter and its table (a list of
`payload -> Msg` functions) in that state. An `event_for_host(state, frame,
handler, payload)` call looks the handler up only when `frame` equals the
stored counter. An event for an older frame, or with an index outside the
table, changes nothing. So the host never holds a `Msg`, and the frame
itself carries only data.

**Frame size bound.** A frame has at most 65,536 nodes. Every attribute list
and text has a bound too: 64 attributes per node and 64 KiB per text. A frame
nests at most 256 levels deep, because a renderer may lay it out recursively.
Each node has the number of children its kind allows (none for a text, one
for an `el`). A host
that receives a frame over a bound doesn't draw it. It shows the error line
(TUI) or the error box (web) that it uses for an unknown version, and it
keeps the app running. So a runaway `view` can't stall or exhaust the host.
The limits are constants of the format version.

Every update sends a whole frame. The TUI redraws it. The web shim diffs it
against the previous frame and changes only the DOM nodes that differ. A
wasm-side diff can come later without changing apps. `View.to_host` and the
text format go away.

### No injection on the web

With no `Html` escape hatch, a `view` must not be able to inject markup or
script. The shim follows these rules, and the conformance suite checks them
with hostile fixtures (`<script>`, `"><img onerror=...>`, `javascript:`,
CSS escapes, ids like `shim-root`):

- Text goes into the DOM only through `textContent` (and `value` for
  `Input.text`). The shim never uses `innerHTML`, `outerHTML`,
  `insertAdjacentHTML` or `document.write`.
- Attributes come from a closed set of typed values: numbers, colours as
  `rgb` numbers, booleans and enums. The shim writes them with
  `element.style.setProperty` or typed DOM properties, never by building
  strings of HTML or CSS. `Font.family` names are written as quoted CSS
  strings with CSS escaping, and the generic families are enums.
- v1 has no URLs at all: no links and no images. When they come, they get
  their own scheme allowlist and a decision (see [Amendment: links and
  images](#amendment-links-and-images)).
- `Element.id name` becomes a prefixed DOM id (`punk-app-<name>`, with the
  name restricted to `[A-Za-z0-9_-]`). So an app id can't collide with the
  shim's own elements.
- Event handlers are attached by the shim with `addEventListener`, never
  as inline `on...` attributes. That also keeps ADR 0007's CSP without
  `unsafe-inline`.

### Accessibility

On the web, inputs are real form elements: `Input.button` is a `<button>`,
`Input.text` an `<input>`, and `Input.checkbox` an
`<input type="checkbox">`. Every `Input` label becomes a real `<label for>`.
`labelHidden "Search"` becomes an `aria-label`, which is why it exists. Focus
is the browser's real focus, so screen readers and the keyboard behave as
usual. In the TUI, labels are drawn as text next to the input.
elm-ui's `Element.Region` (headings, navigation, main, landmarks) is not in
v1. It is a follow-up.

### Migration from `View`

- The TUI's `main` gets `view : Model -> Element Msg`. The `View` module
  stays for one release as a thin layer that builds an `Element`:
  - `column`/`row` become `column`/`row` with `fill` children;
  - `height n`/`width n` become a `px` size;
  - `block title v` becomes `el [Border.width 1, Border.title title] v`;
  - `list sel lines` becomes a `scrollbarY` column whose selected line has a
    reversed background and `inView`;
  - spans become `text` with `Font` and `Background` attributes.
  
  A view written with `View` keeps drawing the same. `punk check` warns that
  `View` is deprecated.
- Only the type changes: `view : Model -> View` becomes
  `view : Model -> Element Msg`. `punk fix` rewrites the annotation and the
  imports. `examples/library` and `examples/counter` move to `Element` in the
  implementation PR. `View` is removed in the release after.

### Example

```elm
view : Model -> Element Msg
view model =
    column [ width fill, padding 8, spacing 16 ]
        [ el [ Font.bold ] (text "Counter")
        , row [ spacing 8 ]
            [ Input.button [ Border.width 1, paddingXY 8 0 ]
                { onPress = Just Decrement, label = text "-" }
            , el [ centerY ] (text (String.fromInt model.count))
            , Input.button [ Border.width 1, paddingXY 8 0 ]
                { onPress = Just Increment, label = text "+" }
            ]
        , Input.checkbox []
            { onChange = SetPaused
            , icon = Input.defaultCheckbox
            , checked = model.paused
            , label = Input.labelRight [] (text "Paused")
            }
        ]
```

With `count = 3`, `paused = True`, focus on the `+` button and a terminal 20
columns wide, the TUI draws this (`▓` marks the focused button, which is drawn reversed):

```
                    
 Counter            
                    
 ┌───┐   ▓▓▓▓▓      
 │ - │ 3 ▓▓+▓▓      
 └───┘   ▓▓▓▓▓      
                    
 [x] Paused         
                    
```

- `padding 8` gives one column at the sides and one row above and below.
- `spacing 16` in the `column` gives one empty row between the children.
- `spacing 8` in the `row` gives one column.
- `Border.width 1` draws a one-cell frame, and `paddingXY 8 0` adds one
  column inside it.

Enter or Space sends `Increment`. Tab moves focus to the checkbox, and Space
there sends `SetPaused False`. In the browser, the same view shows two framed
buttons 8 px apart and a checkbox, all laid out by flexbox.

## Consequences

- One UI vocabulary for punk. An app's `view` is the same code in the
  terminal and in the browser, and only `Cmd`/`Sub` differ per platform.
- Apps stop handling focus, cursor movement and text editing themselves. The
  library example's search field becomes an `Input.text`.
- The TUI host gets a layout pass of its own instead of ratatui's `Layout`,
  because elm-ui's rules (`shrink`, `fillPortion`, min/max, alignment) don't
  map onto it. ratatui is still used to draw cells and borders.
- Two implementations of the layout rules must stay in step. The conformance
  suite is what keeps them honest, and every new attribute needs a fixture.
- The wire format is a contract between the `Element` layer and each
  renderer. It is versioned, and it lives in the platform, not in a package.
- `View` is deprecated for one release, which is a breaking change after
  that. It goes in the release notes.
- No ambit core API change. Mouse support in the TUI is left for a later,
  additive ambit change.

## Follow-ups

- **TUI renderer** (new issue, after acceptance): `platforms/ui/` (`Element`
  modules, the layout crate), the frame format, focus and key routing in the
  TUI host, the `View` shim, `punk fix` for the annotation, and moving
  `examples/library`/`counter`.
- **Conformance suite** `test/ui/`: fixtures plus the TUI checks first, and
  the browser checks once #297 lands.
- **Web renderer** [#297](https://github.com/eelcoh/punk/issues/297): the
  wasm app and DOM shim per this ADR.
- **TUI capabilities** [#226](https://github.com/eelcoh/punk/issues/226):
  typed application commands and streaming work build on this TEA shape.
- **Accessibility regions**: elm-ui's `Element.Region` (headings, nav,
  main, aside, footer) on the web, drawn as plain elements in the TUI.
- **Mouse in the TUI**: an additive `Mouse` event in ambit's tui API. Needs
  Eelco's OK, because it is an ambit API change.

## Amendment: nearby elements and overlays

- **Status**: Accepted (2026-12-20, [#326](https://github.com/eelcoh/punk/issues/326))

### Context

The v1 `Element` layer has no way to draw one element over or beside another
without affecting flow layout. During the `punk-port-tui` dry run
([#320](https://github.com/eelcoh/punk/issues/320)), a delete-confirmation
dialog had to replace the entire list screen with a dedicated `Screen` variant.
Real terminal apps (and web apps) routinely draw confirmations, help screens,
filters, menus, and pickers over an existing screen or table
([#226](https://github.com/eelcoh/punk/issues/226)).

elm-ui models these with **nearby elements** attached as attributes to a parent
element (`inFront`, `behindContent`, `above`, `below`, `onLeft`, `onRight`),
rather than a separate modal API, canvas, or arbitrary absolute positioning.

Boundaries remain unchanged from ADR 0027:

- No ambit core API change. Mouse input stays out of scope.
- Nothing in `roc-lang/roc`.
- No canvas or absolute-positioning API beyond elm-ui's nearby attributes.
- No `Html` escape hatch; both the TUI and web renderers follow the same rules.

### Options considered

#### Which attributes

- **A. Full elm-ui nearby set (recommended).** Add all six attributes:
  `inFront`, `behindContent`, `above`, `below`, `onLeft`, and `onRight`. All six
  share a single placement helper in `platforms/ui/layout`, so supporting the
  full set costs little beyond `inFront` and `below` and avoids a second wire
  change when the web renderer ([#297](https://github.com/eelcoh/punk/issues/297))
  arrives.
- **B. `inFront` and `below` only for v1.** Covers modal dialogs and dropdowns,
  deferring the other four attributes. Acceptable fallback if the TUI pass
  needs to stay smaller.

#### Focus and key routing with `inFront`

This is the main behavioral decision for keyboard-only terminals.

- **A. No focus trap.** `Tab`/`BackTab` keep cycling through both background
  and overlay controls, and `Enter`/`Space` can activate buttons hidden behind
  a dialog. This is unsafe for confirmation dialogs.
- **B. App-managed focus trap.** The app intercepts `Tab`/`BackTab` and other
  keys in `Events.onKey` and steers focus with `Cmd.focus`. That brings back
  the focus boilerplate ADR 0027 removed.
- **C. Inert-behind while an `inFront` overlay holds a focusable element (recommended).**
  While an `inFront` subtree contains at least one focusable element, the
  topmost such `inFront` (last in document/paint order) owns the active focus
  scope. `Tab`/`BackTab` wrap inside it, and everything outside it is inert:
  unreachable by `Tab`, no `Enter`/`Space` activation, and no background
  `Events.onKey`. On the web, this maps directly to the HTML `inert` attribute.
  Global `Sub.onKey` still runs last for keys the dialog does not consume (so
  `Esc` can close a dialog and `Ctrl+C` can still quit). When the overlay
  closes, focus returns to the previously focused element (matched by `id`, then
  path, then nearest preceding focusable). Non-focusable `inFront` overlays
  (toasts, banners) and the other five nearby placements (`behindContent`,
  `above`, `below`, `onLeft`, `onRight`) do not trap focus.

#### Wire representation

- **A. Nearby wrapper node kind `10` (`Nearby`) and `format_version = 3` (recommended).**
  Keep the existing `RocNode` and `RocAttr` structs unchanged (no Roc/Rust ABI
  change). Add `Nearby(U8, Element(msg))` to `Element.Attribute(msg)` (mapped
  by `Element.map`). Encode each nearby attribute as a trailing child node of
  `kind = 10` (`Nearby`), with `size = 1` (the nearby element subtree) and
  `attrs = 1` carrying `tag = 14` (`NEARBY`) with `a = 0..=5`:
  - `0`: `behindContent`
  - `1`: `inFront`
  - `2`: `above`
  - `3`: `below`
  - `4`: `onLeft`
  - `5`: `onRight`

  `frame::build` peels `Kind::Nearby` children into `node.nearby` before
  checking regular `node.children.len()` against the kind's allowed count
  (so an `el` still has exactly 1 regular child plus any number of nearby
  attributes). It rejects `Nearby` at the frame root, with an invalid placement
  code, or with `size != 1` / `attrs != 1`. All nearby subtrees count toward the
  existing frame bounds (`65,536` nodes, `64` attributes per node, `64 KiB`
  text, `256` levels deep). Because `Element.table`
  ([#319](https://github.com/eelcoh/punk/issues/319)) already uses format
  version `2`, bump `format_version` from `2` to `3`.
- **B. Separate top-level overlays list in the frame record.** Requires
  changing the Roc/Rust ABI frame record shape and cross-referencing parent node
  indices. Rejected.

### Decision

Adopt **full elm-ui nearby set (A)**, **inert-behind focus scoping (C)**, and
**wrapper node kind `10` with `format_version = 3` (A)**.

#### API (`Element`)

```elm
inFront : Element msg -> Element.Attribute msg
behindContent : Element msg -> Element.Attribute msg
above : Element msg -> Element.Attribute msg
below : Element msg -> Element.Attribute msg
onLeft : Element msg -> Element.Attribute msg
onRight : Element msg -> Element.Attribute msg
```

(In Roc argument order inside `platforms/ui/element/Element.roc`, each takes
the nearby element as its single argument, matching other one-argument
attributes.)

#### Layout rules (`platforms/ui/layout`)

- A nearby element **never changes its parent's size** (`natural_w` /
  `natural_h` ignore `nearby`).
- It is laid out against the parent's border box `P` (not the parent's padded
  content box).
- It is **clipped to the screen `S`**, not to the parent's box or any ancestor
  `scrollbarY` clip. Its position still follows the parent's scrolled position
  (for example, a `below` dropdown attached to a row inside a scrolled table
  moves with that row). If the parent itself is completely clipped out of sight
  (for example, scrolled off-screen), its nearby elements are not placed or
  painted.
- **Sizing and placement relative to `P`:**
  - `inFront` and `behindContent`: available box is `P`. Child `fill` fills `P`;
    `shrink`/`px` are sized inside `P` (clamped so narrow screens never panic)
    and aligned within `P` using `alignLeft`/`centerX`/`alignRight` and
    `alignTop`/`centerY`/`alignBottom`.
  - `above`: anchored with its bottom edge at `P.y` (`y = P.y - h`); horizontal
    alignment and `fill` width follow `P.x..P.x + P.w`.
  - `below`: anchored with its top edge at `P.y + P.h` (`y = P.y + P.h`);
    horizontal alignment and `fill` width follow `P.x..P.x + P.w`.
  - `onLeft`: anchored with its right edge at `P.x` (`x = P.x - w`); vertical
    alignment and `fill` height follow `P.y..P.y + P.h`.
  - `onRight`: anchored with its left edge at `P.x + P.w` (`x = P.x + P.w`);
    vertical alignment and `fill` height follow `P.y..P.y + P.h`.
- On a narrow terminal, boxes clip cleanly to `S` and sizes clamp at `>= 0`;
  layout never panics.

#### Painting and cell-grid rules (TUI)

- **Paint order** for a node `N`:
  1. `N`'s own background and border.
  2. `N`'s `behindContent` nearby elements, in document order.
  3. `N`'s content and regular children.
  4. `N`'s `above`, `below`, `onLeft`, `onRight`, and `inFront` nearby elements,
     in document order.
- **Clearing underneath:** When a nearby element draws a `Background.color` or
  `Border.width`, the TUI host first resets every cell inside its clipped box
  to `' '` (with the overlay's background/default style) so underlying text,
  borders, and highlights do not bleed through.
- **Wide characters at edges:** Overlapping text overwrites cell by cell. If an
  overlay edge lands on either half of a 2-cell wide character (for example CJK
  text in a table cell behind a dialog), the remaining half-glyph cell is
  replaced with `' '` so no broken wide character is left on screen.

#### Focus and key routing

This is a **deliberate deviation from elm-ui**: elm-ui itself has no focus
trap. We add the inert-behind rule for keyboard-only terminals (matching the
web's `inert` attribute), just as the main ADR records text wrapping inside
`fill` parents as a deviation, so future changes do not revert it.

- Maintain a focus scope stack derived from the current frame: if one or more
  `inFront` subtrees contain a focusable element, the active focus scope is the
  **topmost** (last in document/paint order) such `inFront` subtree.
- When a new focus scope becomes active, move focus to its first focusable
  element in tree order unless `Cmd.focus` targets another focusable element
  inside that same scope.
- `Tab`/`BackTab` wrap strictly within the active scope; elements outside it
  are inert (cannot receive focus, do not activate on `Enter`/`Space`, and
  their `Events.onKey` handlers do not run).
- `Sub.onKey` still runs last for any key not handled inside the active scope,
  so global shortcuts such as `Esc` (close dialog) and `Ctrl+C` (quit) keep
  working. Because unconsumed keys still reach `Sub.onKey`, the app must check
  whether a dialog is open inside its global shortcut handler (for example, a
  `d = delete` shortcut must not fire again behind an open delete dialog).
- Nested `inFront` dialogs stack naturally: closing the inner dialog activates
  the outer dialog's scope, and closing the last focusable `inFront` restores
  focus to the previously focused background element (by `id`, then path, then
  nearest preceding focusable). The host keeps at most one saved focus entry
  per open `inFront` scope across frames, with the saved focus-restore stack
  bounded to the frame's nesting depth (`256`).
- Non-focusable `inFront` overlays (e.g. a status toast) and the other five
  nearby placements do not create a focus trap.

#### Wire format (`format_version = 3`)

- Keep `RocNode` and `RocAttr` layouts unchanged.
- Add node kind `10` (`Kind::Nearby`), requiring `size == 1` and `attrs == 1`,
  and attribute tag `14` (`tag::NEARBY`) with `a` in `0..=5` (`0` =
  `behindContent`, `1` = `inFront`, `2` = `above`, `3` = `below`, `4` =
  `onLeft`, `5` = `onRight`).
- Emit nearby wrapper nodes after a parent's regular children so older tree
  order semantics remain simple and deterministic.
- `frame::build` validates placement codes, arity, and non-root placement, and
  enforces the existing frame bounds across regular and nearby subtrees alike.
- Bump `format_version` in `Element.roc` and `VERSION` in
  `platforms/tui/host/src/frame.rs` from `2` to `3`.

Format version `4` ([#365](https://github.com/eelcoh/punk/issues/365)) adds
attribute tags `65` (a text input's kind: several lines, a current or a new
password, with flags to show it and to check spelling) and `66` (its input
mode, numeric or decimal). It is a new version because a host that skipped
the tags would show a password in clear text.

Format version `4` also carries elm-ui's look
([#366](https://github.com/eelcoh/punk/issues/366)), since no host from an
earlier release reads version 4 frames:

- Node kind `11`: a wrapped row (`wrappedRow`), laid out by the shared rules.
- A colour is `0xTTRRGGBB` with `TT = 255 - alpha`, so an opaque colour keeps
  its version 3 value.
- Attribute tags `15` (alpha, in thousandths), `16` (pointer), `17` (clip:
  `a` = 1 x, 2 y, 3 both), `28` and `29` (letter and word spacing, in
  hundredths of a pixel), `44` (border width per side, packed as padding:
  `a = top << 21 | right`, `b = bottom << 21 | left`), `45` (border style:
  0 solid, 1 dashed, 2 dotted) and `46` (shadow: `a` the colour, `b` 1 for
  inset, the text `x,y,size,blur`).
- Tag `20` carries the weight in `a` (100 to 900; 0 is bold, as before).
- Tag `18` marks a state (`a` = 1 `mouseOver`, 2 `focused`, 3 `mouseDown`)
  and is followed by its `b` decorations, which count in the node's
  attributes. Only the decoration tags (`15`, `20`–`24`, `30`, `41`, `46`)
  may follow; a host refuses a frame with any other, or with a state past
  the node's attributes.

#### Web renderer mapping ([#297](https://github.com/eelcoh/punk/issues/297))

- A parent with nearby elements establishes a containing block
  (`position: relative`).
- Each nearby element is rendered `position: absolute`, anchored to the parent
  box using the same six rules, with `behindContent` below normal content and
  the other placements above it in document order.
- While an `inFront` overlay contains a focusable element, mark siblings outside
  the active overlay subtree with the HTML `inert` attribute so keyboard focus
  and assistive technology match the TUI focus scope.
- Because the representation is pure typed `Element` nodes and attributes,
  ADR 0027's no-injection guarantees continue to hold unchanged.

#### Example

```elm
view : Model -> Element Msg
view model =
    Element.el
        ( [ Element.width Element.fill, Element.height Element.fill ]
            ++ ( case model.confirmDelete of
                    Just title ->
                        [ Element.inFront (confirmDialog title) ]

                    Nothing ->
                        []
               )
        )
        (booksTable model)

confirmDialog : Str -> Element Msg
confirmDialog title =
    Element.column
        [ Element.centerX
        , Element.centerY
        , Element.width (Element.px 240)
        , Border.width 1
        , Border.title " Delete? "
        , Background.color panelBg
        , Element.padding 8
        , Element.spacing 16
        ]
        [ Element.text title
        , Element.row [ Element.spacing 16, Element.alignRight ]
            [ Input.button [ Border.width 1 ] { onPress = Just Cancel, label = Element.text "No" }
            , Input.button [ Border.width 1 ] { onPress = Just Confirm, label = Element.text "Yes" }
            ]
        ]
```

Drawn over a table in a 40-column terminal (dialog centred, `Yes`/`No` trapping
`Tab`, underlying cells cleared and split wide characters blanked):

```
┌ Library · 6 ─────────────────────────┐
│  L K C Title                  Author │
│  · ● ┌ Delete? ────────────────────┐ │
│  ● · │                             │ │
│  ● ● │ Dune                        │ │
│  ● ● │                             │ │
│  ● · │              ┌──┐  ▓▓▓▓▓▓▓  │ │
│  ● · │              │No│  ▓▓Yes▓▓  │ │
│  ● · │              └──┘  ▓▓▓▓▓▓▓  │ │
│      └─────────────────────────────┘ │
└──────────────────────────────────────┘
```

### Consequences

- Apps can express confirmations, menus, pickers, filters, and help dialogs
  directly over the current screen using elm-ui's model, without inventing a
  separate modal API or canvas.
- Reuses `platforms/ui/layout` and the existing frame bounds; keeps `RocNode`
  and `RocAttr` ABI structs unchanged.
- Bumps the frame format from version `2` to `3`.
- No ambit core change, no mouse dependency, and nothing in `roc-lang/roc`.
- `Tab` focus trapping and cell-level clearing (including split wide-character
  handling) live once in the platform host rather than in every app.

### Step 2 follow-up (after acceptance)

Once Eelco accepts this amendment, create a follow-up implementation issue
covering:

- `Element.inFront`, `behindContent`, `above`, `below`, `onLeft`, `onRight` and
  wire encoding (`kind = 10`, `tag::NEARBY = 14`, `format_version = 3`) in
  `platforms/ui/element/Element.roc` (synced to `platforms/tui/Element.roc`).
- Nearby layout and screen-clipping rules in `platforms/ui/layout`.
- TUI renderer painting order, interior clearing, and split wide-character
  replacement in `platforms/tui/host`.
- `inFront` focus scoping (inert-behind, nested stacking, focus restoration) in
  `platforms/tui/host`.
- `test/ui` conformance fixtures: overlay over a table (including wide CJK
  text), dialog at a narrow width, and `Tab`/`BackTab` staying inside the
  dialog.
- A confirmation dialog in `examples/embed` or `examples/catalog`.
- Updating `skills/punk-tui-screen/SKILL.md` and `skills/punk-port-tui/SKILL.md`
  (including the app's duty to guard global `Sub.onKey` shortcuts while a dialog
  is open), `platforms/tui/README.md`, `src/punk/llms.in.md` (and `llms.txt`),
  and `CHANGELOG.md`.


## Amendment: links and images

- **Status**: Accepted 2026-12-25 by Eelco ([#364](https://github.com/eelcoh/punk/issues/364), [#478](https://github.com/eelcoh/punk/pull/478))

### Context

ADR 0027 kept URLs out of the shared layer: "v1 has no URLs at all: no
links and no images. When they come, they get their own scheme allowlist
and a decision." This amendment is that decision.

Real apps need both. The voetbalpool app ([#364](https://github.com/eelcoh/punk/issues/364))
has 7 links and shows flags and logos in 12 places. The Markdown package
([#366](https://github.com/eelcoh/punk/issues/366)) reads links but can only
show them as styled text.

A URL is the one value in a view that can make the browser do something on
its own: run script (`javascript:`), load from anywhere (`<img src>`), or
send data in a request. So it needs the same treatment as the origins of
`[capabilities.http]` ([ADR 0030](0030-browser-effects.md)): declared in
`punk.toml`, checked by the compiler where it can, checked by the shim
always, and enforced by the page's policy.

### Options considered

#### The type of a URL

- **A. `Str`, as in elm-ui, with three checks (recommended).** `link`,
  `newTabLink` and `image` take the URL as `Str`, as elm-ui does. The
  compiler checks a literal URL against `punk.toml` (P501), the shim checks
  every URL in every frame against the same rules before it writes it, and
  the page's policy (`img-src`) refuses what slips past both. This is the
  approach ADR 0030 takes for HTTP. Ported elm-ui code works unchanged.
- **B. A typed `Url` (`Url.route "/teams"`, `Url.asset "flags/nl.svg"`,
  `Url.external "https://..."`).** This catches more at compile time, but
  only for literals, which A catches too. It differs from elm-ui in every
  call, and a URL from data (an API's link) still needs a runtime check, so
  the shim's check stays either way.

#### Which link targets

- **A. Declared origins (recommended).** A link may go to a fragment route
  (`#/teams/3`), a path on the page's own origin (`/about`, `help.html`), or
  an `https:` URL whose origin is in `[capabilities.links] allow`. This is fail-closed and matches `[capabilities.http]`:
  a reviewer sees in `punk.toml` where the app can send its users.
- **B. Any `https:` URL.** This is simpler, but a link can carry data in its
  query to any site, and the app's `punk.toml` would no longer say where
  its users go.

#### `mailto:` links

- **A. Behind `mailto = true` under `[capabilities.links]` (recommended).**
  A `mailto:` link opens the user's mail program with an address, subject
  and body the app chose. It sends nothing by itself, but it can carry data
  out of the page to an address the app picked, so it is declared like any
  other target. The flag covers every address, because listing addresses
  would not fit contact links from data.
- **B. Always allowed.** Simpler, and common on the web. The argument for it:
  the user sees the mail before it is sent. Against it: `punk.toml` would
  not say that the app can start mail.

#### Where images come from

- **A. Bundled assets, plus declared origins (recommended).** An image is a
  file under the project's `[assets]` folder, which `punk build` copies into
  `build/assets/`, or an `https:` URL whose origin is in
  `[capabilities.images] allow`. `img-src` is `'self'` plus those origins.
- **B. Bundled assets only.** This is the strictest option, but logos that
  come from an API (a team's crest URL) could not be shown.

### Decision

Options A for each of the four choices (`mailto:` behind a flag).

#### API (`Element`, as in elm-ui)

```elm
link : List (Attribute msg) -> { url : Str, label : Element msg } -> Element msg
newTabLink : List (Attribute msg) -> { url : Str, label : Element msg } -> Element msg
image : List (Attribute msg) -> { src : Str, description : Str } -> Element msg
```

`description` is the image's text for screen readers and for the terminal.
`""` marks a decorative image (`alt=""`), as in elm-ui. `Input.button`
stays the way to run a `Msg`: a link only navigates.

#### What a URL may be

One function decides this in the compiler (`src/punk/capabilities.zig`)
and one in the shim (`browser.mjs`), with the same table of cases tested in
both. A URL is at most 2048 bytes with no control characters, spaces,
backslashes or `<`, `>`, `"`, `'` and `` ` ``.

The check looks at the URL twice: as written, and as the browser resolves
it (`new URL(raw, location.href)`). Both must pass, and the shim writes the
resolved `href` or `src`, not the raw text, so what was checked is what the
browser gets. A scheme is compared in lower case (`HTTPS://` is `https:`),
and an absolute URL must start with `scheme://`: `https:evil.example`
(no slashes), `//evil.example`, `/\evil.example` and percent-encoded
slashes at the start of a path (`/%2F%2Fevil.example`) are refused, because
browsers read some of them as another host.

| URL | `link` / `newTabLink` | `image` |
|-----|-----------------------|---------|
| `#...` (a fragment route, [ADR 0030](0030-browser-effects.md)) | yes | no |
| a relative path (`about.html`, `/help`, `?q=1`), no `..` segment, resolving to the page's own origin | yes | only `assets/...` without a leading `/` (`assets/flags/nl.svg`) |
| `https://host[:port]/...` | if its origin is in `[capabilities.links] allow` | if its origin is in `[capabilities.images] allow` |
| `http://localhost`, `127.0.0.1`, `[::1]` (development) | if listed | if listed |
| `mailto:...` | only with `mailto = true` under `[capabilities.links]` | no |
| anything else (`javascript:`, `data:`, `blob:`, `file:`, `vbscript:`, `//host`, `https:host` without `//`, `/\host`, `/%2F%2Fhost`, other schemes) | no | no |

Cases in the shared table include, besides the rows above: `HTTPS://Allowed.example/x` (allowed, normalized), `https:evil.example`,
`//evil.example`, `/\evil.example`, `/%2F%2Fevil.example`,
`java\tscript:x`, ` javascript:x` (leading space), `assets/../secret.png`
and `/assets/x.png` for an image (refused: an image path has no leading
`/`, so it works whatever path the app is served under).

**Relative links leave the app's document.** A link to `about.html` or
`/help` loads another page from the same origin. The app has no say over
that page: the static host must serve it, and if it doesn't, the user gets
the host's 404. Only a fragment link (`#/...`) stays inside the app. The
docs and the skill say so, and recommend fragment routes for the app's own
screens.

- The **compiler** checks every literal URL (the record field `url` or `src`
  that is a string literal). A URL outside the rules is P501, as an HTTP
  origin is. A literal image under `assets/` must exist as a file, or it is
  P501 too. `capabilities.json` lists the declared origins.
- The **shim** checks every URL in every frame. A URL that fails is not
  written: a link becomes its label without `href`, and an image becomes its
  description as text. The console gets one warning per URL, and the app
  keeps running (ADR 0027: degrade, never fail at runtime).
- The **policy** gets `img-src 'self'` plus the origins of
  `[capabilities.images] allow`. It was `img-src 'none'`. Links need no
  directive: the shim's check is the enforcement, as browsers don't
  support `navigate-to`.

#### `punk.toml`

```toml
[assets]
dir = "assets"                      # copied to build/assets/

[capabilities.links]
allow = ["https://en.wikipedia.org"]
mailto = true                       # mailto: links

[capabilities.images]
allow = ["https://crests.example.com"]
```

Origins are normalized as in `[capabilities.http]` (scheme, host, port; no
path or wildcard). `[assets]` is for the browser platform, like `[fonts]`.
The asset files go through the same name rules as fonts (letters, digits,
`.`, `-`, `_` in each path segment) and the same checks: an image is a
`.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`, `.avif` or `.svg` file whose first
bytes match its type, at most 8 MiB. An SVG shown through `<img>` can't run
script, so it is allowed.

#### Web renderer

- `link` is an `<a href>` with `referrerpolicy="no-referrer"`; its `href` is
  the resolved URL that passed the check. `newTabLink`
  adds `target="_blank"` and `rel="noopener noreferrer"`.
- A fragment link changes the fragment, so `Nav.onFragment` sees it as it
  sees the back button.
- `image` is an `<img src alt>` with `referrerpolicy="no-referrer"`,
  `loading="lazy"`, `decoding="async"` and no `crossorigin`. Its size comes
  from `width`/`height` as for any element.
- The shim writes `href` and `src` through the DOM properties after its
  check, never by building markup.

#### Terminal renderer

- `link` and `newTabLink` draw their label underlined and are focusable,
  like a button. Enter or Space on one hands the URL, after the same check,
  to the program that runs the app (`App::on_link`, a new optional callback
  in the tui host, outside ambit's core API). Without one, nothing happens.
  A fragment link does nothing in the terminal, which has no fragment.
- `image` draws its description, or nothing for a decorative image.

#### Wire format

- Node kind `12` is a link and `13` an image.
- Attribute tag `67` carries a link's URL (`a` = 1 for a new tab), and `68`
  an image's source with `69` its description.
- If this lands before the next release, it is part of format version `4`,
  since no released host reads version 4. Otherwise it is version `5`.
- A host refuses a link without tag `67`, an image without `68`, and a URL
  longer than 2048 bytes.

#### Tests

- The table of URL cases in one file, run against the compiler's check and
  the shim's.
- A hostile fixture in `test/browser`: `javascript:`, `data:`,
  `JaVaScRiPt:` with control characters, `//evil.example`, `..` paths, a URL
  from data outside `allow`, `"><script>` in a URL and in a description.
  None may become an `href` or `src`, and the page under its built policy
  logs no violation.
- A conformance fixture in `test/ui`: a link that takes focus and is
  activated in the sim (the callback receives the URL), and an image drawn
  as its description.

### Consequences

- Apps can link to their own routes, their own pages and declared sites,
  and show bundled and declared images, with the same three-layer checks as
  HTTP.
- `punk.toml` says where an app's users can be sent and where its images
  come from. A reviewer reads it there, not in the code.
- The page's policy loosens from `img-src 'none'` to `'self'` plus declared
  origins, and only for images.
- The Markdown package's links can become real links in apps that declare
  their targets. A link to an undeclared site stays text, by the shim's
  rule.
- Icons are bundled images. There is still no inline SVG and no `Html`.

### Implementation (after acceptance)

In separate PRs, "Part of #364":

1. The URL rules in `capabilities.zig` and the shim with their shared table
   of cases, the `[assets]`, `[capabilities.links]` and
   `[capabilities.images]` tables, P501 for literals, `img-src` in the
   policy, and `punk build` copying the assets.
2. `link`, `newTabLink` and `image` in `Element.roc` (synced), the wire
   format, frame checks in both hosts, the web and terminal renderers, and
   `App::on_link`.
3. The hostile and conformance fixtures. The Markdown example uses real
   links. Docs, llms.txt, the skills and the CHANGELOG.


## Amendment: accessible choices, toggle state and regions

- **Status**: Accepted 2026-12-30 by Eelco ([acceptance confirmation](https://github.com/eelcoh/punk/pull/648#issuecomment-8223101307)).
- **Context**: [#606](https://github.com/eelcoh/punk/issues/606), [Direction](https://github.com/eelcoh/punk/issues/606#issuecomment-8172797642), the voetbalpool form ([#565](https://github.com/eelcoh/punk/issues/565)).
- **Scope**: Design proposal and implementation issue split only. The accepted decisions above remain in force; these APIs do not exist yet.

### Context

punk-lang's form controls have labels and keyboard focus, but a button cannot
expose whether it is toggled, a step link cannot expose that it is current,
and a mutually exclusive choice has no radio-group control. The voetbalpool
currently puts a chosen-state description on an image inside a button. That
fallback is sufficient for deployment, but does not describe the button's
state or the current step independently of an image or colour.

Audit at main `ddd66847`:

| Area | Present | Missing |
| --- | --- | --- |
| Shared `Input.roc`, browser and TUI copies | Buttons, checkbox, text variants, visible/hidden labels | `radio`, `radioRow`, `option`, pressed-state attribute |
| Shared `Element.roc` and `src/punk/stdlib.zig` | Layout, links/images, events and focus | A Region module and current-step attribute |
| Browser shim | Native controls, labels, stable id/path focus, inert overlay scopes | Radio groups and structural/state accessibility metadata |
| TUI host | Focus traversal, input key routing, checkbox markers | Radio group traversal and visible toggle/current markers |

In particular, none of elm-ui's `mainContent`, `navigation`, `aside`, `footer`,
`heading` or `description` is exposed today. `announce` and `announceUrgently`
are also absent; live announcements need a separate lifecycle decision and
are deferred. The basic structural subset below is small: fixed metadata on
existing containers, without new events or effects.

### Options considered

1. **Descriptions and colours in application code.** Smallest change, but
   leaves selection semantics and keyboard behavior to each app. Keep this as
   a compatibility fallback, not the shared API.
2. **Arbitrary roles/ARIA attributes or HTML.** Broad, but lets a view claim
   radio/tab semantics without implementing their behavior. It conflicts with
   the closed attribute set and no-escape-hatch rule. Rejected.
3. **A bounded shared vocabulary, with platform-owned behavior (recommended).**
   Port elm-ui's radio shape and structural Region subset; add the two fixed
   state attributes in the Direction. Browser semantics and terminal markers
   are part of each operation's contract, not optional app boilerplate.

### Decision

Adopt option 3. No ambit core change, no Roc
upstream change, no raw HTML, and no new application capability or host grant.

#### API

Punk-facing signatures, with `Region` imported as `Platform.Region` like
`Platform.Input` and `Platform.Font` (elm-ui calls it `Element.Region`):

```elm
Input.option : equatable -> Element msg -> Input.Option equatable msg
Input.radio : List (Element.Attribute msg)
    -> { onChange : equatable -> msg
       , options : List (Input.Option equatable msg)
       , selected : Maybe equatable
       , label : Input.Label msg
       }
    -> Element msg
Input.radioRow : List (Element.Attribute msg)
    -> { onChange : equatable -> msg
       , options : List (Input.Option equatable msg)
       , selected : Maybe equatable
       , label : Input.Label msg
       }
    -> Element msg
Input.pressed : Bool -> Element.Attribute msg
Region.current : Element.Attribute msg
Region.mainContent : Element.Attribute msg
Region.navigation : Element.Attribute msg
Region.aside : Element.Attribute msg
Region.footer : Element.Attribute msg
Region.heading : Int -> Element.Attribute msg
Region.description : Str -> Element.Attribute msg
```

`Input.Option` is opaque. Existing structural `equatable` is sufficient;
functions cannot be option values. There is no new constraint/type-system
feature. `radio` lays out options vertically; `radioRow` horizontally, reusing
the same behavior. The first release includes `option` with the platform's
radio marker, not `optionWith`, custom state renderers, disabled individual
options or new `Input` label variants.

The app owns `selected`, just as it owns a checkbox's `checked`. `Nothing`,
or a selected value absent from `options`, displays no selection. At most one
option index is checked: the first value equal to `selected`. Use unique
values for distinct choices; duplicate values denote the same choice, with
that first match authoritative. The host never compares application values.
An empty group draws its label but has no option or tab stop.

The group label is required and uses the existing visible/hidden label API.
Options need meaningful labels, may include descriptive images, and must not
contain nested interactive controls. Images keep their existing description
and decorative-image rules. `Element.map` maps the new handlers as it maps
existing inputs. This is a choice control even when styled as a bar: it does
not claim `tablist`/`tab`/`tabpanel` semantics. A full tabs API remains separate.

#### Browser radio groups and keys

Use a labelled group containing real `<input type="radio">` controls and
associated option labels. Each group has a shim-generated, app-scoped name;
two groups cannot uncheck one another. Keep styling within the existing
closed style vocabulary. Native checked state and the accessibility tree
must agree after every render; a role on a generic clickable row is not a
substitute for a radio control.

The host supplies the ordinary non-toolbar radio interaction described by
[WAI's radio pattern](https://www.w3.org/WAI/ARIA/apg/patterns/radio/): one
Tab/BackTab entry, at the selected option or first option if none is selected.
The remaining options have `tabindex=-1`. Entering alone sends no change.
Arrows move and select in list order with wraparound; Space selects the
focused choice. Already-selected activation emits no change. A click on a
label activates its option. The shim normalizes native reverse-entry behavior
when none is selected rather than relying on browser differences.

A selection change sends exactly one `onChange` message for the new value;
handling a key and the resulting native change must not send duplicates.
Consumed navigation does not reach ancestor `Events.onKey` or `Sub.onKey`.
Enter is not an implicit form submission or extra radio action; it follows
existing routing when unconsumed. No toolbar role is introduced.

The model remains authoritative on the next frame, including when an app
ignores a change. Internal group identity derives from stable element id/path;
focus includes the option index within that group. Re-rendering a stable list
preserves focus. If a focused option disappears, use the surviving selected
option, otherwise the first option; an empty/removed group uses the existing
preceding-focus fallback. Reordering options requires the same stable list/id
care as other controls. Overlay scoping wins: an inert background group is
not a tab stop and cannot receive selection or navigation events.

#### Fixed toggle and step state

| Attribute | Browser | TUI |
| --- | --- | --- |
| `Input.pressed True/False` on `Input.button` | `aria-pressed="true"/"false"` on the real button | `[on] ` / `[off] ` before its ordinary label |
| `Region.current` on a link | `aria-current="step"` on its real anchor | `> ` before its ordinary label |
| No corresponding attribute | Remove the state property; ordinary button/link | No state marker |

`pressed` describes a two-state toggle, not transient mouse-down styling or
exclusive radio selection. It neither creates a handler nor toggles the
model; `onPress = Nothing` stays inactive and the model still supplies the
state. Keep the accessible button name stable across toggle states, following
[WAI's button pattern](https://www.w3.org/WAI/ARIA/apg/patterns/button/).
The first version has no mixed/tri-state value. The terminal keeps the
button's ordinary focus/frame behavior and uses word markers so a toggle
button is distinct from a checkbox's `[x]`/`[ ]`. Reserve the width of the
longer marker (including its gap) for both states so its label does not shift.

`current` is the fixed step token specified by the Direction, not arbitrary
`aria-current` strings or `aria-selected`. An app puts it on only one link in
a logical step set and removes it when the current step changes. It adds no
navigation, URL permission, focus movement or automatic collection inference.
The module placement is deliberate: `Input` owns attributes that describe
an input control's state, hence `Input.pressed`; `Region` owns a location's
structural or navigational meaning, hence the current step. `Region.current`
is our closed extension, not an elm-ui function or a new general Link module.
Link URL authorization remains unchanged. This distinction follows
[WAI-ARIA 1.2's current-state definition](https://www.w3.org/TR/wai-aria-1.2/#aria-current).

State decorations must be applied and removed on every patch; reusing a DOM
node cannot leave a previous state behind. Attributes on an inapplicable
node do not change its role or turn it into a control: ignore them with a
bounded diagnostic, as a predictable degradation. Malformed wire values
still fail frame validation. There is no generic role/attribute setter.

#### Structural Region subset

| API | Browser mapping | Terminal mapping |
| --- | --- | --- |
| `mainContent` | `role="main"` on a layout container | Ordinary content/layout |
| `navigation` | `role="navigation"` on a layout container | Ordinary content/layout |
| `aside` | `role="complementary"` on a layout container | Ordinary content/layout |
| `footer` | `role="contentinfo"` on a layout container | Ordinary content/layout |
| `heading n` | `role="heading"` and `aria-level` 1–6 | Bold where supported, otherwise plain; unchanged spacing |
| `description text` | Plain-text `aria-label`, as in elm-ui | Ordinary visible content; no extra focus target |

These roles annotate existing `el`, row, column, wrapped-row or paragraph
containers without replacing native input/link roles. `heading` is structural
and does not prescribe font size; use an outer container around a linked
heading. Clamp the public heading level to 1–6, preventing a dynamic value
from breaking the renderer. When multiple structural attributes target one
container, the last one wins deterministically. Removing it clears both role
and heading level. This extends the existing fixed DOM allowlist, not the
markup or CSS API.

`description` is an accessible name, not a tooltip or arbitrary descriptive
HTML. It may name an icon-only button or a landmark; it must not override the
typed label of a text field, checkbox or radio option/group. Those labels win.
On an ordinary button/link it overrides the accessible name only, leaving
visible content unchanged; authors must retain the visible label's meaning.
The shim sets it as a bounded string, never as markup. Landmark names should
be meaningful; distinguish repeated navigation regions with different names.
See [WAI's landmark guidance](https://www.w3.org/WAI/ARIA/apg/practices/landmark-regions/).

There is no `banner`, general `region`, `form`, `search`, live-region, focus
or announcement API in this amendment. The structural subset is a small
implementation follow-up; if it needs a broader host change, return to #606
for an explicit scope decision before adding it. The state/radio decision
does not silently authorize a larger accessibility API.

#### Terminal behavior

A radio group is one Tab/BackTab stop, not one stop per option. Arrows and
Space follow the same selection/event contract as the browser and stay within
the active overlay scope. Render every option's label with `(*) ` for the
selected index and `( ) ` otherwise; focus reversal/decorations are distinct
from selection. No mouse support or ambit API extension is needed.

The toggle and current-step markers above are visible with `NO_COLOR` and
without colour or an application's custom styling. Include marker width in
layout/clipping, preserve labels, and handle narrow screens and wide Unicode
characters under the existing cell-grid rules. Region roles add no tab stops;
headings/landmarks keep their ordinary content. `NO_COLOR` preserves bold
where the terminal supports it; a terminal without bold shows headings as
plain text with the same content and layout. The text markers remain visible
regardless of bold support. This does not claim terminal screen-reader
support beyond the existing text output.

#### Shared format and bounds

The shared source in `platforms/ui/element` is synced to browser/TUI as today.
Radio groups/options carry only bounded node data, the chosen index, label
metadata and existing frame-scoped handler references. Application option
values stay in the Roc-side handler table; no renderer serializes a `msg`,
compares values or holds an application closure.

Keep `RocNode`/`RocAttr` ABI layouts, but introduce distinct closed node/attribute
codes and validate enum/boolean ranges, radio-group/option child counts,
selected-index bounds and handler references in both hosts. Recognized public
attributes on inapplicable targets follow the ignore/diagnostic rule above. Reuse the current
frame limits for total nodes/attributes, nesting and strings, including option
labels and names. Duplicate state properties have deterministic last-wins
semantics; a group has only one selected-index field. Reject unknown or
malformed wire data with the existing error view, without crashing the host.

Each implementation ticket introducing its new node/attribute codes takes
its own major frame-version bump: from today's 4 to 5 for #646, then 5 to 6
for #647 (use the next free majors if another accepted change lands first).
The second ticket does not reuse the first ticket's version, even if they
ship in one release. This removes a same-release scheduling dependency. Old
hosts must reject the new frame rather than silently erase accessible state
or treat each option as a plain button.

Every such implementation PR must also set the minimum host release in
`src/punk/project_cli.zig` to the first release shipping its new format, and
add a too-old-host regression. The current code separates server
`oldest_host` from UI `oldest_tui_host`; raise the UI floor as needed, without
raising the server floor for a UI-only change. The browser's bundled/prebuilt
Wasm host, module copies and DOM shim must likewise be packaged with the
matching format. At the audit revision both native floors are v0.1.13, which
is still unreleased; do not assume that is still the next release when
implementation starts.

If #647 ships after the release containing #646, it raises the UI host floor
again to its own release. If both first ship in the same release, their
format majors are still distinct but the minimum shipping release can be
the same. Test old native hosts failing with the upgrade instruction before
execution, matching browser bundles, and mismatched frames failing with the
existing error view. No CSP relaxation, egress declaration, clipboard/storage
operation or OS grant is needed.

### Consequences

- A mutually exclusive choice, a toggle and a current step have different,
  explicit semantics. Apps keep state in their normal TEA model.
- New `Platform.Region` names/layout metadata remain a closed shared API;
  the compiler's public module/function tables and synced platform modules
  must move together at implementation time.
- The shim/TUI own group focus, markers and single-message delivery instead
  of every app implementing them inconsistently. This adds grouped-focus
  state and format validation work in both hosts.
- The first version deliberately leaves advanced radio styling, true tab
  widgets and live announcements for later decisions.
- Automation can verify roles, names, focus and state, but is not a claim of
  universal accessibility. Record a manual browser/screen-reader smoke in the
  implementation evidence, alongside keyboard and terminal tests.

### Implementation split and acceptance

The Backlog implementation split from #606 is
[#646](https://github.com/eelcoh/punk/issues/646) (radio groups) followed by
[#647](https://github.com/eelcoh/punk/issues/647) (states and basic Region).
Eelco accepted the amendment on 2026-12-30, so acceptance no longer blocks
these unassigned Backlog tickets. They do not inherit this coder claim or a
Todo position. Recheck file ownership before implementation, especially shared
compiler/reference files under concurrent review.

1. **Radio groups (#646, implemented):** shared `option`/`radio`/`radioRow`, frame encoding and
   validation, generated/synced module exposure, browser native controls and
   grouped focus, matching terminal controls. Browser and terminal fixtures
   cover initial/absent selection, empty groups, duplicate values, label
   activation, one Tab stop, arrow wrapping, one message per change, two
   independent groups, ignored updates, re-render/removal and inert dialogs.
2. **Fixed states and basic Region (#647):** `pressed`/`current`, the audited
   structural subset, closed mapping/patch removal in both hosts, stable
   names and visible no-colour markers. Fixtures cover true/false/absent
   state, inactive buttons, multiple landmarks, dynamic heading levels,
   conflicting/inapplicable attributes, hostile text and focus preservation.
3. **Release acceptance shared by both tickets:** separate format bumps and
   minimum UI-host release checks as specified above; version mismatch/malformed-frame and
   existing frame-limit tests; compiler tables, module copies and docs drift
   checks; browser accessibility-tree role/name/checked/current assertions;
   keyboard-only and terminal snapshots, including `NO_COLOR`, narrow cells
   and wide characters. Update the actual API reference, tutorial/examples,
   browser/TUI recipes and CHANGELOG only with the implementation, then
   regenerate llms.txt. Keep existing text/checkbox/link/dialog regressions.

- [x] Claude reviewed the amendment and Eelco accepted it (2026-12-30).
- [x] Implementation issues for radio groups and states/Region are linked here.
- [x] No proposed API is advertised as implemented by this ADR-only change.

### Primary references

Checked 2026-12-30; these inform the design, not a dependency upgrade:

- [elm-ui 1.1.8 Input API/source](https://github.com/mdgriffith/elm-ui/blob/1.1.8/src/Element/Input.elm): radio/option shapes and required labels. The proposal ports the design, not its implementation.
- [elm-ui 1.1.8 Region API/source](https://github.com/mdgriffith/elm-ui/blob/1.1.8/src/Element/Region.elm): fixed structural names and `description` as an accessible name. The additional live-announcement functions are intentionally deferred.
- [WAI radio interaction](https://www.w3.org/WAI/ARIA/apg/patterns/radio/) and [button interaction](https://www.w3.org/WAI/ARIA/apg/patterns/button/): reference behavior for the controls above.
- [WAI-ARIA 1.2 current state](https://www.w3.org/TR/wai-aria-1.2/#aria-current) and [landmarks](https://www.w3.org/WAI/ARIA/apg/practices/landmark-regions/): meaning of the fixed tokens and structural roles.
