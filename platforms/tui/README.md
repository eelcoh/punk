# punk's tui platform

The platform for punk terminal apps. Its host is written in Rust, on
[ambit](https://github.com/eelcoh/ambit)'s `tui` platform: ambit owns the
terminal (raw mode, the alternate screen, restoring it on exit, error and
panic), the event loop and the worker threads, and draws with ratatui. The
punk app is the Elm architecture: a model, an `update` for every message, a
`view` that says what the screen shows, and `subscriptions` that say what the
app listens to.

```
app [Model, Msg, main] { Platform: platform "tui" }

import Platform.Tui as Tui
import Platform.Cmd as Cmd
import Platform.Sub as Sub
import Platform.Clock as Clock
import Platform.Element as Element
import Platform.Font as Font
import Platform.Border as Border

type alias Model =
    { count : Int
    , paused : Bool
    }

type Msg
    = Pressed Tui.Key
    | Tick Int

main =
    { init = init, update = update, view = view, subscriptions = subscriptions }

init : (Model, Cmd Msg)
init =
    ({ count = 0, paused = False }, Cmd.none)

update : Msg -> Model -> (Model, Cmd Msg)
update msg model =
    case msg of
        Pressed (Char "q") -> (model, Cmd.quit)
        Pressed (Char "p") -> ({ model | paused = not model.paused }, Cmd.none)
        Pressed _ -> ({ model | count = model.count + 1 }, Cmd.none)
        Tick _ -> ({ model | count = model.count + 10 }, Cmd.none)

subscriptions : Model -> Sub Msg
subscriptions model =
    if model.paused then
        Sub.onKey Pressed
    else
        Sub.batch [Sub.onKey Pressed, Clock.every 1000 Tick]

view : Model -> Element Msg
view model =
    Element.column [Element.width Element.fill, Element.height Element.fill]
        [ Element.el [Font.bold] (Element.text "Counter")
        , Element.el
            [ Element.width Element.fill
            , Element.height Element.fill
            , Border.width 1
            , Border.title "Count"
            ]
            (Element.text (String.fromInt model.count))
        ]
```

The app exposes its `Model` and `Msg` types and `main`, a record of its four
parts. As in Elm, `update` gets only the app's own messages: keys, pastes, the
terminal's size and time come in through `subscriptions`, which the platform
asks again after every update, so the model decides what the app listens to.

| Module | What it has |
|--------|-------------|
| `Sub` | `Sub.none`, `Sub.batch [..]`, `Sub.map f sub`, `Sub.onKey toMsg` (a `Tui.Key`), `Sub.onPaste toMsg` (a `Str`), `Sub.onResize toMsg` (columns, rows: once at the start, and again when the terminal changes) |
| `Tui` | `Tui.Key`: `Char "a"` (shift applied: `"A"`), `Ctrl "c"`, `Alt "x"`, `Enter`, `Esc`, `Backspace`, `Delete`, `Tab`, `BackTab`, `Up`, `Down`, `Left`, `Right`, `Home`, `End`, `PageUp`, `PageDown`, `Insert`, `F Int` |
| `Cmd` | `Cmd.none`, `Cmd.quit`, `Cmd.batch [..]`, `Cmd.after ms msg`, `Cmd.map f cmd`, `Cmd.focus id`, `Cmd.blur` |
| `File` | `File.read path toMsg` (`Result Str Str`), `File.list path toMsg` (`Result (List Str) Str`, folders end in `/`) |
| `Command` | host commands of the embedding program ([ADR 0028](../../docs/adr/0028-tui-host-commands-and-jobs.md)): `Command.define name encode decode`, `Command.run command arg toMsg` (`Result reply Command.Error`); jobs with `Command.job name encode progress done`, `Command.start key job arg toMsg` (`Progress p` any number of times, then one `Done (Result done Command.Error)`) and `Command.cancel key`; `Command.Error` is `Failed why`, `BadReply why` or `Cancelled` |
| `Clock` | `Clock.now toMsg` (a `Cmd`: milliseconds since 1970), `Clock.every ms toMsg` (a `Sub`: the time, every `ms` milliseconds) |
| `Time` | elm/time, shared with the browser (`platforms/ui/time`): `Time.here toMsg` (the zone, with its changes from 1970 to 2100; the program gives it with `App::with_zone`, which `punk new tui` reads from `TZ` or `/etc/localtime`, else UTC), `Time.utc`, `Time.customZone`, `toYear`/`toMonth`/`toDay`/`toWeekday`/`toHour`/`toMinute`/`toSecond`/`toMillis zone posix`, `millisToPosix`, `posixToMillis` |
| `Element`, `Font`, `Background`, `Border`, `Events`, `Input`, `Region` | elm-ui's API ([ADR 0027](../../docs/adr/0027-shared-element-ui-layer.md)): `el`, `row`, `column`, `paragraph`, `table`, `indexedTable`, `text`, `none`, `map`; `width`/`height` with `fill`, `shrink`, `px`, `fillPortion`, `minimum`, `maximum`; `padding`, `spacing`, alignment, `scrollbarY` and `inView`, nearby elements (`behindContent`, `inFront`, `above`, `below`, `onLeft`, `onRight`), `id`, `rgb255`; `Font.bold`, `Font.color`, ...; `Background.color`; `Border.width`, `Border.rounded`, `Border.title`; `Events.onClick`, `Events.onKey`, `Events.onFocus`, `Events.onLoseFocus`; `Input.button`, `Input.text`, `Input.checkbox`, `Input.radio`, `Input.radioRow` with labels and placeholders; `Input.pressed` (`[on]`/`[off]` before a button's label), `Region.current` (`> ` before a link's), `Region.heading` (bold) and the other `Region`s, which draw nothing |

Lengths are pixels, as on the web: the terminal draws 8 px as one column and
16 px as one row (half up, at least one when not zero). The layout rules are
elm-ui's, in `platforms/ui/layout` (shared with the conformance suite in
`test/ui`). One deviation: a `text` in a parent that isn't `shrink` wraps.

Focus belongs to the platform. Tab and BackTab move it through inputs and
elements with `onClick` or `onKey`, in tree order; the focused element is
drawn reversed. A key goes first to the focused input (text editing, Enter or
Space on a button, Space on a checkbox, Space and the arrows in a radio group,
which is one stop for Tab), then to `Events.onKey` of the focused
element and its ancestors (nearest first), then to `Sub.onKey`. Focus is kept
by `Element.id`, or else by the element's place in the tree.

When one or more `Element.inFront` overlays contain a focusable element, the
topmost one forms the active focus scope: `Tab`/`BackTab` wrap strictly inside
it, background elements are inert (their inputs and `Events.onKey` handlers do
not run), nested dialogs stack naturally, and closing the dialog restores the
previously focused element. Unconsumed keys still reach `Sub.onKey`, so apps
must guard global shortcuts while a dialog is open (while still allowing keys
like `Esc` to close it and `Ctrl+C` to quit).


## Effects are commands

As in Elm, the app never does anything itself: `update` gives back a `Cmd`,
a value that describes work, and the platform does it and answers later with
a `Msg`. `File.read "library.json" Loaded` gives `Msg (Loaded (Ok text))` or
`Msg (Loaded (Err why))`. The host does that work on ambit's worker threads,
so the screen keeps responding; the punk app itself only ever runs on the
screen's thread, one event at a time.

The app reads files only in the folder its wiring gives it (ambit's `Dir`,
read-only, no `..`, no symlinks out). A path outside it isn't there to ask
for.

Other effects belong to the program that embeds the app: it implements them
as host commands ([ADR 0028](../../docs/adr/0028-tui-host-commands-and-jobs.md)).
`punk.toml` lists them, and `punk check` holds the code to that list:

```toml
[tui.commands]
"catalog.scan" = {}                                  # Command.define
"books.copy"   = { progress = true, serial = true }  # Command.job, one at a time
```

A name is lowercase words with `.` between them (at most 64 bytes); it
becomes a Rust method by turning `.` into `_`. A name the code uses and the
list doesn't have is an error (P501), and so is `Command.define` on a
`progress = true` name or `Command.job` on one without it. A listed name the
code doesn't use is a warning (`punk check --schema`), and `capabilities.json`
records the commands the code uses. From the list, `punk build` writes a
`Commands` trait for the host crate (its `build.rs` runs `punk-project
tui-commands` into `OUT_DIR/commands.rs`, which `src/lib.rs` includes), with
one method per command; a command without a handler is a Rust compile error:

```rust
use my_app::{Commands, WithCommands};

struct Kobo { /* ... */ }

impl Commands for Kobo {
    fn catalog_scan(&self, arg: &str, cancel: &punk_tui::Cancel) -> Result<String, String> { /* ... */ }
    fn books_copy(&self, arg: &str, job: &punk_tui::Job) -> Result<String, String> {
        // job.progress(json) after each book; stop when job.cancelled()
    }
}

let app = my_app::init(folder, clock).with_commands(Kobo { /* ... */ });
```

A handler gets the JSON the app's encoder wrote and gives the JSON for its
decoder, or `Err(why)`, which the app gets as `Failed why`. It runs on a
worker thread; a panic ends the app (`panic = "abort"`). The app defines each command
with an encoder and a decoder (JSON text both ways) and runs it with
`Command.run`; a job (`Command.job`) reports progress, runs under a key the
app picks, and is cancelled with `Command.cancel` or by starting the key
again. The app sees only the newest progress while it is busy, exactly one
`Done` per run, and nothing from a run it cancelled or superseded. A
cancelled run is told so (`cancelled()`, checked between items), and a queued
serial run that was cancelled never starts. Replies and progress messages are
at most 64 KiB.

## How an app is built and run

`punk build` makes an archive (`libapp.a`) that does no I/O. A small Rust
crate links it with the host library `punk-tui` (in `host/`) and picks the
capabilities and the backend:

```rust
// The app, with its capabilities: the folder that holds library.json, and the clock.
pub fn init(folder: impl Dir, clock: impl Clock) -> punk_tui::App {
    punk_tui::App::new(folder, clock)
}

// main.rs: on a real terminal, in the colours it shows. An `Element` colour is RGB: none when
// NO_COLOR is set and non-empty (keeping modifiers and reversed focus), truecolor when COLORTERM
// says so, else the nearest of 256 (TERM=...-256color), else of the 16.
let colors = punk_tui::Colors::detect_env(no_color.as_deref(), colorterm.as_deref(), term.as_deref());
let app = init(NativeDir::open(path)?, StdClock::new()).with_colors(colors);
ambit_tui_native::run(app, Default::default())?;

// tests: on ambit's sim, keys in and the screen out as text, with time under control.
let mut sim = Sim::new(init(folder, clock.clone()), clock, 60, 12);
sim.key('s').keys("/guin");
assert!(sim.screen().contains("Library · 2 of 6"));
```

A link (`Element.link`, `newTabLink`) is underlined and takes focus. Enter
or Space on it hands its URL to the program, which opens it as it sees fit,
but only an `https://` URL whose origin is in `[capabilities.links] allow`,
or `mailto:` with `mailto = true` (ADR 0027, amendment "links and images").
`links()` in the generated `commands.rs` is that list:

```rust
let app = init(folder, clock).on_link(links(), |url| {
    let _ = std::process::Command::new("xdg-open").arg(url).spawn();
});
```

A fragment route or a path of a web site has no meaning in a terminal, so
those links do nothing; nor does any link without `on_link`. An image
(`Element.image`) draws its description.

Examples:

- `examples/counter/`: the counter above, with `src/Main.punk` and
  `.punk/host/`. Run `punk test` from its project directory.
- `examples/catalog/`: the tutorial's "Ask the host": a folder listed a
  page at a time by a host command, the marked files copied by a serial
  job with progress and stop, and a failed page shown and read again.
- `examples/library/`: the library view of
  [crossload](https://github.com/eelcoh/crossload) (sorting, marking,
  searching, and copying the marked books to the Kobo as a host job with
  progress), with its tests on the sim. Its `main.rs` implements the job.
- `examples/embed/`: an existing Rust binary that owns `main`, parses CLI
  flags, runs first-run setup, saves settings through a host command, shows an
  `Element.inFront` confirmation dialog before resetting the greeting, restarts
  the embedded punk TUI app (`ui/`), verifies PTY terminal restoration (normal
  quit, restart, and handler panic), and builds with `--offline` from the
  vendored host crates.
- `test/ui/`: the conformance fixtures of the `Element` layer: `inputs`
  (buttons, checkboxes, text inputs, focus, and `inFront` focus trapping),
  `commands` (host commands and jobs against fake handlers: round trip, bad
  replies, coalesced progress, cancel, supersede, serial) and `layout` (fill,
  portions, spacing, padding, alignment, minimum and maximum, wrapping, tables,
  and nearby overlays over wide CJK text). The layout
  tests check relations between the boxes of elements with an `Element.id`
  (`App::rect_of`), not pixel values, so the web renderer can check the same.

```
zig build
cd examples/library/.punk/host
cargo test                     # on ambit's sim
cargo run -- .. /media/KOBOeReader  # on your terminal: the books of ../library.json
```

## Embedding a punk app in your Rust program

When an existing Rust program owns `main` (CLI flags, settings validation,
first-run setup, native handles), keep the punk TUI app in a subfolder (for
example `ui/`) with its own `punk.toml` and `src/Main.punk`, and depend on its
generated `.punk/host` crate as a path dependency (library only, no `[[bin]]`).
[`examples/embed/`](../../examples/embed/) is the complete working model.

1. **Depend on the app crate.** In the embedder's `Cargo.toml`, add
   `my-ui = { path = "ui/.punk/host" }` along with `ambit-caps`,
   `ambit-caps-native`, `ambit-tui-native`, and `punk-tui` pinned to the same
   ambit commit.
2. **Build and pin the compiler.** Keep the app crate's `build.rs` invoking
   `punk build --target=<target> --output=$OUT_DIR/libapp.a src/Main.punk` and
   `punk-project <punk> tui-commands $OUT_DIR/commands.rs` (or run `punk build`
   before Cargo if you build in two steps). Check `punk --version` in `build.rs`
   against a pinned release version and panic with a clear message on mismatch.
   `src/lib.rs` exposes `init(clock)` and `include!(concat!(env!("OUT_DIR"), "/commands.rs"))`.
3. **Restart without a new quit API.** Run `ambit_tui_native::run(app, Default::default())`
   in a loop in `main`. Before returning `Cmd.quit` from your `settings.save`
   reply branch, let the Rust `settings_save` handler write the settings file
   atomically and set a host `Arc<AtomicBool>` restart flag. When `run` returns,
   the terminal has already been restored (and is also restored on panic); check
   the flag to either reload settings/capabilities and loop, or exit with your
   own `ExitCode`.
4. **Offline, self-contained builds.** If the embedder only depends on crates
   in the vendored host graph (`tools/release/vendor-hosts.sh`),
   `cargo build --locked --offline` succeeds using the vendored crates directory
   and the compiled binary needs no punk installation at runtime.

## How the host and the app talk

`main.roc` keeps the app's model in a `Box`, together with the replies it
still waits for and the event handlers of the frame on the screen. Each entry
point (`roc_tui_init`, `roc_tui_update` for a key, paste or resize,
`roc_tui_event` for an event of the view, `roc_tui_reply` for an answer to a
command (progress, its result, or why it failed), `roc_tui_tick` for a timer) gives the host back: the commands as typed
records (`{ id, name, arg, key, kind }`: run a command, stop a run, quit,
focus, blur; see `Cmd.to_host`), the new box, the timers the subscriptions ask for (one length
in milliseconds per line, see `Sub.to_host`), and the screen as a frame of
typed values (ADR 0027, see `Element.frame` and `host/src/frame.rs`). The
frame holds only data: an event attribute holds the index of its handler, and
the host reports `(frame, index, payload)`; an event for an older frame
changes nothing. A frame over its bounds (65,536 nodes, 64 attributes a node,
64 KiB a text, 256 levels deep) is not drawn: the host shows an error line and
the app keeps running.

A key, a paste or a resize goes to the app's update once for each
subscription that listens to it, and not at all when none does. The host
starts a timer when a length appears in the subscriptions and stops it when
the length is gone; a timer that was stopped and started again begins anew.

## Not done yet

- Mouse input (needs an additive ambit change), `Element.Region`.
- Writing files and the network as built-in commands (an embedding program
  can offer them as host commands).
