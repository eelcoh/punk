# Ask the host: a catalog of files

A terminal app does no effects itself. The platform has a few commands of
its own (`File.read`, `Clock.now`, `Cmd.after`), and everything else is
done by the program that runs the app: the Rust host in `.punk/host/`.
The app asks for that work with **host commands**, typed values like any
other `Cmd`, and gets a message back.

This page builds a catalog of files. It lists a folder a page at a time,
so the list fills while the rest is read, and copies the files you mark
into another folder, with progress and a key to stop. A page that can't
be read doesn't end the app: it says why, and `r` reads on. The whole app
is [`examples/catalog`](https://github.com/eelcoh/punk/tree/main/examples/catalog).

```sh
punk new tui catalog
cd catalog
```

## The commands, in `punk.toml`

Every host command the app uses is listed in `punk.toml`. That list is what
the app may ask of its host, and a reviewer reads it like the other
capabilities:

```toml
{{#include ../../../examples/catalog/punk.toml:commands}}
```

`catalog.page` is a plain **command**: it answers once. `files.copy` is a
**job** (`progress = true`): it reports progress while it runs, and can be
stopped. `serial = true` makes copies run one at a time, in the order they
were asked for, as a disk wants.

`punk check` holds the code to this list: a command the code uses and the
list doesn't have is an error (P501), and so is a job written as a plain
command. A name is lowercase words with dots between them.

The commands talk JSON, with the `json` package that comes with punk, so
`punk.toml` needs no `[packages]` for it. The catalog has no timer, so take
`clock = true` out of `[capabilities]`: what is not listed is denied.

## Three modules

The app is split the way an Elm app often is. `src/Main.punk` holds the
model, `update` and the view of the whole screen. `src/Catalog.punk` holds
the host commands and the data they carry, and `src/View.punk` the parts of
the view that don't need the model. Every module of the app sees the
platform and packages of `punk.toml`, so `Catalog` imports
`Platform.Command` and `View` imports `Platform.Element` as `Main` does, and
calls them the same way. Only `Main` has to expose what the platform wants
(`Model`, `Msg`, `main`).

## The model

```punk
{{#include ../../../examples/catalog/src/Main.punk:model}}
```

`Reading` says how far the reading of the catalog is. `Broken Str` holds why
it stopped, so the view can show it and `r` knows to read on. `init` asks
for the first page right away. `GotPage` is the answer to a page, and
`Copied` is everything the copy job reports.

## The commands, in punk

In `src/Catalog.punk`:

```punk
{{#include ../../../examples/catalog/src/Catalog.punk:commands}}
```

A host command talks JSON: the app says how to write its argument
(`E.encode`) and how to read the answer (`D.parse` with a decoder), so
the types are checked on both sides of the call. `Command.define` makes a
command: here `Command Int Page`, which takes the index of the first file
and answers with a page. `Command.job` makes a job, `Command.Job (List Str)
Progress Int`: it takes the names, reports `Progress` records, and answers
with how many files it copied.

The app runs a command with the message for its answer, in `src/Main.punk`:

```punk
{{#include ../../../examples/catalog/src/Main.punk:commands}}
```

`Command.run catalogPage from GotPage` is a `Cmd`, like `File.read path
Loaded`: the host does the work off the screen's thread, and the answer
comes back as `GotPage (Ok page)` or `GotPage (Err why)`.

## Update

```punk
{{#include ../../../examples/catalog/src/Main.punk:update}}
```

**Streaming.** When a page arrives, `update` adds it and, if more come,
asks for the next one from where the list ends. The list fills page by
page, and the app stays responsive in between: keys are handled as they
come. (A job's progress is not the way to stream results: when the app is
busy it sees only the newest progress, as a progress bar should.)

**Errors.** `Err why` is one of `Failed reason` (the host said why),
`BadReply reason` (the answer didn't decode) or `Cancelled`. A failed page
sets `Broken`, and that's all: the app keeps running, and `r` asks for the
page again from where it stopped.

**A job.** `Command.start "copy" copyFiles model.marked Copied` starts the
job under the key `"copy"`. The app gets `Copied (Progress p)` any number
of times, then exactly one `Copied (Done result)`. `Command.cancel "copy"`
stops it: the app gets `Done (Err Cancelled)` at once, and the host tells
the job to stop before its next file. Starting `"copy"` again would replace
the running copy in the same way.

## Changing the model

```punk
{{#include ../../../examples/catalog/src/Main.punk:changes}}
```

These are plain functions again, and tested next to the code:

```punk
{{#include ../../../examples/catalog/src/Main.punk:tests}}
```

## The view

```punk
{{#include ../../../examples/catalog/src/Main.punk:view}}
```

One line of the list is in `src/View.punk`. It doesn't need the model,
only whether the file is selected and marked, so it works for any `msg`:

```punk
{{#include ../../../examples/catalog/src/View.punk:line}}
```

A reading error comes first on the status line, because the user can do
something about it. The size goes on the right: the name takes the room
that is left (`Element.width Element.fill`), and the size its own width.

## The host

`punk build` reads `[tui.commands]` and writes a Rust trait for the host
crate, `Commands`, with one method per command. The program that runs the
app implements it; a command without a method doesn't compile. The handlers
here read and write their JSON with `serde_json`, so add it to the host crate:

```sh
(cd .punk/host && cargo add serde_json)
```

In `.punk/host/src/main.rs`:

```rust
use catalog::{Commands, WithCommands};
use punk_tui::{Cancel, Job};

struct Files { from: PathBuf, to: PathBuf }

impl Commands for Files {
    fn catalog_page(&self, arg: &str, _: &Cancel) -> Result<String, String> {
        // {"from": n} -> {"entries": [{"name", "size"}], "more": bool}
    }

    fn files_copy(&self, arg: &str, job: &Job) -> Result<String, String> {
        // for each file: stop if job.cancelled(), copy it, job.progress(...)
    }
}

let app = catalog::init(StdClock::new()).with_commands(Files { from, to });
```

A handler gets the JSON the app's encoder wrote and returns the JSON for
its decoder, or `Err(reason)`, which the app gets as `Failed reason`. It
runs on a worker thread. Because the app can quit or cancel at any moment,
the copy writes to `name.part` and renames it at the end: a stopped copy
leaves no half file behind. The
[whole wiring](https://github.com/eelcoh/punk/blob/main/examples/catalog/.punk/host/src/main.rs)
also refuses a name with a path in it. The host crate of the example is called
`punk_catalog`; yours is `catalog`, so change that name when you copy from it.

```sh
punk check src/Main.punk
punk build
mkdir -p /tmp/copies
build/catalog ~/Downloads /tmp/copies
```

## Test it

The sim tests give the app a fake host: a `Commands` that serves pages of
two files and fails one page once. The sim runs host work at once, so a
job's progress arrives, in order, before its result. From the
[tests](https://github.com/eelcoh/punk/blob/main/examples/catalog/.punk/host/tests/sim.rs):

```rust
#[test]
fn a_broken_page_is_shown_and_r_reads_on() {
    let fake = Fake {
        fail_at: Arc::new(Mutex::new(Some(2))),
        ..Fake::default()
    };
    let mut sim = start(&fake);
    assert_eq!(lines(&sim)[1], "┌ 2 files, stopped ──────────────────────────────┐");
    // The app keeps running: keys still work, and r reads on from the third file.
    sim.key(' ').key('r');
    assert_eq!(*fake.pages.lock().unwrap(), [0, 2, 2, 4]);
    assert_eq!(lines(&sim)[1], "┌ 5 files ───────────────────────────────────────┐");
}
```

```sh
punk test
```
