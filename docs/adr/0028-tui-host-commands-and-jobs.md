# ADR 0028: Typed Host Commands and Streaming Jobs for the TUI

- **Status**: Accepted (2026-12-20)
- **Context**: [#295](https://github.com/eelcoh/punk/issues/295) (this ADR), the TUI round ([#226](https://github.com/eelcoh/punk/issues/226)), [ADR 0027](0027-shared-element-ui-layer.md) (the `Element` layer and its frame), [ADR 0023](0023-ambit-roc-platforms.md) (ambit as the base of the platforms), [ADR 0025](0025-request-needs-and-middleware.md) (the platform does not depend on the `json` package)

## Context

A punk TUI app can ask its platform for a few built-in effects: `File.read`,
`File.list`, `Clock.now` and `Cmd.after`. Each one is a `Cmd` that the host
runs on ambit's worker threads. The answer comes back as one
`Cmd.Reply = { ok : Bool, text : Str }` (`platforms/tui/Cmd.roc`).

A real terminal app needs more, and the reference app for this round
(#226) shows what. Its effects belong to the program that embeds it, not to
punk: scanning a catalog, copying files to a device, editing metadata. They
run long, report progress and can be cancelled. Some of them must never
overlap (one device, one session). Today there is no way to:

1. let the embedding program offer its own work to the punk app, with
   **typed** arguments and replies instead of `{ ok, text }`;
2. report **progress** (several messages) before one final result;
3. tell one run of a job from another, so that **late replies** from a run
   the app has moved on from are ignored;
4. **cancel** a running job, or run jobs **one at a time**.

ambit's tui platform already has most of the runtime side.
`Cmd::Task`/`Cmd::Serial` run work on the worker pool or one at a time.
`Progress` delivers messages before the result. `ambit-tui-sim` runs both
deterministically in tests. ambit has no cancellation, but a cancel flag that
the host passes to the work needs no ambit change.

Constraints: no change to ambit's core API; nothing in roc-lang/roc; the
`tui` platform does not depend on the `json` package (as in ADR 0025); and
an app can't make the host fail.

## Options considered

### How a command gets its types

**A. Types in `punk.toml`.** Declare the argument and reply types in the
manifest, and generate punk code from them. That puts a second type syntax
in TOML and moves the types away from the code that uses them.

**B. A typed value in punk, a name in `punk.toml` (chosen).** The app defines
each command once, in punk, with its encoder and decoder. `punk.toml` only
lists the names (and how each one runs). The compiler checks that the two
agree, as it already does for capabilities (P501).

**C. One generic `Host.call name argText toMsg`.** No types at all. This is
what the reference app does today with `{ ok, text }`, and it is what this
ADR removes.

### Who owns `main`

**A. The punk app, with commands as plugins.** The host would have to load
the embedding program's code. That doesn't fit how punk TUI apps are built.

**B. The embedding Rust program (chosen, and already the case).** A punk TUI
app is an archive that a small Rust crate links and wires (`App::new(folder,
clock)` in its `main` and in its tests). That crate opens the native
handles (directories, devices, sessions) and implements the commands. The
punk app sees only the data the commands give it.

## Decision

### A command, in punk

```elm
scan : Command ScanRequest Catalog
scan =
    Command.define "catalog.scan" encodeScanRequest (D.parse Catalog.decoder)

update msg model =
    case msg of
        Refresh ->
            ( { model | status = "Scanning…" }, Command.run scan { folder = model.folder } Scanned )

        Scanned (Ok catalog) -> ...
        Scanned (Err (Command.Failed why)) -> ...
        Scanned (Err (Command.BadReply why)) -> ...
```

- `Command arg reply` is a value. `Command.define name encode decode` takes
  the name as a string literal, an encoder `arg -> Str` and a decoder
  `Str -> Result reply Str`. Apps build both with the `json` package (`D.parse decoder` is such a function). The
  platform only ever sees text, so it does not depend on `json`.
- `Command.run command arg toMsg : Cmd msg`. The reply arrives as
  `toMsg (Result Command.Error reply)`.
- `Command.run` itself performs nothing, so it has no `!`. Like
  `File.read` and `Cmd.after`, it builds a `Cmd`: a description of an
  effect that the platform performs after `update` returns. `update` stays
  pure and testable by comparing the `Cmd` it returns. The effect is real,
  but it runs in the host's handler, and it is visible where it matters:
  `punk.toml` lists the command and `capabilities.json` records it. This is
  the TEA split between the app and the runtime, not punk's server style,
  where `!` marks a function that performs an effect directly.
- `Command.Error` is `Failed Str` (the host's handler said no),
  `BadReply Str` (the reply didn't decode, with the decoder's message) or
  `Cancelled` (see jobs below). A reply that doesn't decode is an error the
  app handles. It never crashes the app or the host.
- Arguments and replies are JSON text. The encoder and decoder are the
  app's, so the types are checked where they are used.

### A command, in `punk.toml`

```toml
[tui.commands]
"catalog.scan" = {}
"books.copy"   = { progress = true, serial = true }
"books.remove" = { serial = true }
```

- Every `Command.define` and `Command.job` name must be listed here (a new
  check rule, next to P501). An unlisted name is a compile error. A listed
  name that no code uses is a warning.
- **Names** follow one grammar: `[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*`, at most
  64 bytes. A name becomes its Rust method by turning every `.` into `_`
  (`"catalog.scan"` is `catalog_scan`). `punk check` refuses, as an error on
  `punk.toml`, a name outside the grammar, two names that map to the same
  method (`"a.b"` and `"a_b"`), and a name that maps to a Rust keyword
  (`"fn"`, `"self"`, `"type"`). So the generated code always compiles, and a
  mistake is reported where it was made, not as a rustc error in generated
  code.
- **One rule ties the two kinds together: `Command.job` if and only if
  `progress = true`.** `Command.define` on a `progress = true` name is a
  compile error, and so is `Command.job` on a name without it.
  `Command.start` takes a job, `Command.run` takes a command, so the types
  keep the rest in step.
- `serial = true` runs the command on ambit's serial queue (`Cmd::Serial`):
  one at a time, in the order asked, while other work goes on. A queued run
  that is cancelled or superseded before its turn never starts: the platform
  checks its flag and generation just before it calls the handler, and drops
  it. This is the
  `Cmd.serial` the issue asked for. It belongs to the command, because "must
  not overlap" is a property of the effect (one device), not of one call.
- `capabilities.json` records the commands the code uses, as it does for the
  other capabilities. A reviewer sees a new host effect as a change to
  `punk.toml`.

### A command, in Rust

`punk build` generates a trait from `punk.toml` into the app's host crate,
with one method per command:

```rust
pub trait Commands: Send + Sync + 'static {
    fn catalog_scan(&self, arg: &str, cancel: &Cancel) -> Result<String, String>;
    fn books_copy(&self, arg: &str, job: &Job) -> Result<String, String>;
    fn books_remove(&self, arg: &str, cancel: &Cancel) -> Result<String, String>;
}

// The wiring, in main.rs and in the tests:
punk_tui::App::new(folder, clock).with_commands(MyCommands::open(paths)?)
```

- A command the app declares and the wiring doesn't implement is a **Rust
  compile error**, not a runtime failure.
- `arg` is the JSON the app's encoder produced. The handler parses it with
  serde (or anything else), and returns JSON text or a reason it failed. The
  trait takes and gives text, not generated serde types, for the reason of
  ADR 0025: the platform doesn't depend on `json`. The types are defined
  once, in punk, and the handler's crate picks its own JSON library.
- **A handler that panics ends the app**, like any other bug in the host.
  The TUI host crates build with `panic = "abort"`, as the server hosts do,
  so a panic can't be caught and turned into `Failed`. The panic hook
  restores the terminal first. The handlers are the embedding program's own
  trusted code. A handler that can fail returns `Err`, which the app gets as
  `Failed why`.
- `Job` (for a `progress = true` command) gives the handler
  `job.progress(json)` for progress messages and `job.cancelled()`, a flag it
  checks between items (see below). Any other command gets `Cancel`, which
  has only `cancelled()`, so a handler can't send progress the app has no
  type for: that is a Rust compile error.
- **Bounds.** A reply or a progress message is at most 64 KiB, as a text in
  an ADR 0027 frame. A bigger reply becomes `Failed "the reply is larger than
  64 KiB"`. A bigger progress message is dropped, with a log line.
- Handles stay in Rust. The app gets opaque ids (strings) in replies and
  sends them back in arguments. The handler validates every id against the
  current state before it acts, because the app is not trusted to keep them
  current.

### Jobs: progress, identity, cancellation

```elm
copy : Job CopyRequest CopyProgress CopyDone
copy =
    Command.job "books.copy" encodeCopy (D.parse progressDecoder) (D.parse doneDecoder)

update msg model =
    case msg of
        StartCopy ->
            ( model, Command.start "copy" copy { ids = model.marked } Copying )

        CancelCopy ->
            ( model, Command.cancel "copy" )

        Copying (Command.Progress p) -> ( { model | copied = p.done }, Cmd.none )
        Copying (Command.Done result) -> ...
```

- `Command.start key job arg toMsg`. The **key** is the app's own name for
  the job (`"copy"`, or a book id), so the app holds the job's identity in
  its model without the platform handing out ids.
- The app gets any number of `Progress p` messages, then **exactly one**
  `Done (Result Command.Error done)`.
- **Supersede.** Starting a key that is still running cancels the old run.
  Everything the old run still sends, including its `Done`, is dropped. The
  platform tracks a generation per key and drops every reply that is not
  from the current one. So a late reply from a superseded run never reaches
  `update`.
- **Cancel.** `Command.cancel key` sets the run's cancel flag. It also
  delivers `Done (Err Cancelled)` at once and drops everything the run sends
  after that. The app's model doesn't have to wait for the handler to notice.
  The handler sees `job.cancelled()` at its next check, for example between
  two books, and stops. Work cannot be stopped mid-item: Rust has no safe
  way to kill a thread. So "cancel" means "between items", as in the
  reference app.
- Cancelling a key with no running job does nothing.
- **Progress is coalesced.** While `update` is busy, the platform keeps only
  the newest progress message per key. A handler that reports per byte can't
  flood `update`, and the app sees the latest state. `Done` is never
  coalesced, and it always comes after the last progress message of its run.
- **`Cmd.quit` doesn't wait.** The platform sets every running job's cancel
  flag, restores the terminal and exits. The process doesn't wait for
  handlers to notice, so a handler can be cut off in the middle of an item.
  A handler that writes to a device must be safe to interrupt that way, for
  example by writing to a temporary name and renaming at the end.

### How it crosses the host boundary

Commands join the typed step record of ADR 0027. They replace today's text
lines (`<id>\t<kind>\t<arg>`):

- a command is `{ id, name, arg, key, kind }`, where `kind` is run, start or
  cancel;
- a reply comes back as `roc_tui_reply(state, id, phase, text)`, where
  `phase` is progress, done or failed.

The platform's Roc side keeps the waiting replies and the generation per key
in its boxed state, next to the handler table of ADR 0027. Built-in commands
(`File.read`, `File.list`, `Clock.now`, `Cmd.after`) keep their own modules
and use the same mechanism. Their replies become typed (`Result Str Str`
stays the punk type), so `Cmd.Reply = { ok, text }` goes away as a public
type.

### Tests

The app's host crate tests commands on `ambit-tui-sim` with a fake
`Commands` implementation. The sim runs tasks inline and delivers progress
in order, before the result. That is enough to test:

- that a typed command round-trips;
- that a reply that doesn't decode becomes `BadReply`;
- that progress, then one `Done`, arrives in order, and that progress is
  coalesced while `update` is busy;
- that superseding a key drops the old run's replies, and that a queued
  serial run that was cancelled never starts;
- that a cancel sent while progress is being delivered produces
  `Done (Err Cancelled)` and drops the rest.

A handler that stops between items when `job.cancelled()` is set is tested
in plain Rust, without the sim. If a test needs a worker that pauses mid-task
under the sim, that is an additive change to `ambit-tui-sim` (test-only). It
needs its own OK first.

## Consequences

- The embedding program offers typed effects to a punk TUI app without
  changing punk or ambit, and the compiler and the Rust compiler check both
  ends. `punk.toml` shows every host effect an app can ask for.
- Long-running work reports progress and can be cancelled, and the app never
  sees a reply from a run it has given up on.
- `Cmd.Reply = { ok, text }` and the text command protocol go away. Apps that
  use only `File`, `Clock` and `Cmd.after` don't change.
- Cancellation is cooperative, so a handler that never checks can't be
  stopped early. The app still gets its `Done (Err Cancelled)` at once.
- `serial` is per command and uses ambit's single serial queue. Named
  queues (two devices that may run at the same time) would need an ambit
  change, and are left for when an app needs them.
- No ambit core API change.

## Follow-ups

- Implementation issue: `Command`/`Job` modules in the `tui` platform, the
  check rule and `capabilities.json` entry, the generated `Commands` trait
  and `with_commands`, the typed reply path, and sim tests. After
  [#294](https://github.com/eelcoh/punk/issues/294), because both change the
  step record.
- The reference app's integration (#226) builds on this.
- The browser platform can adopt the same `Command` shape for its host
  effects later (#287). That needs its own decision.
