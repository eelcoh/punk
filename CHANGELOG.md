# Changelog

## Unreleased

### Breaking changes

- **`capabilities.json` moves to `.punk/capabilities.json` ([ADR 0029](docs/adr/0029-project-model-and-name-resolution.md), [#390](https://github.com/eelcoh/punk/issues/390)).** `punk check --schema` writes it in the project's `.punk/` folder (still committed), and its `"uses"` lists the modules per capability, without line numbers, so moving code no longer changes it. `punk check --uses` (and `--uses --json`) prints the file, line and column of each use. The next `--schema` run deletes `src/capabilities.json`. For this release the old place still works: `punk check` warns about it (`P603`), and builds read it, with a cargo warning from the host's `build.rs`. Both files at once is the error `P505`. Hosts made with an earlier `punk new` read `src/capabilities.json` in their `build.rs`, so for them `--schema` keeps the file in the old place and says so: copy the block from `tools/new/build.rs` (`.punk/capabilities.json`, old place as fallback) into the host before the next release, then run `--schema` again to move the file.

### Compiler

- **`punk check` on a module of an app checks the app ([#342](https://github.com/eelcoh/punk/issues/342), [ADR 0029](docs/adr/0029-project-model-and-name-resolution.md)).** `punk check src/View.punk` used to check a sibling module on its own, without the app's platform, and gave false Roc errors such as "pf.Element does not exist" (also in VS Code on save). It now checks the app's main module, which checks the sibling in the app's context, and reports each problem in its own file.
- **Name errors fail closed, with codes ([ADR 0029](docs/adr/0029-project-model-and-name-resolution.md), [#387](https://github.com/eelcoh/punk/issues/387)).** An import of a module that isn't there is `P701` (it was Roc's "file not found" for a `.roc` file), and modules that import each other in a circle are `P707`, with the chain of files. The existing errors for a qualified name its module doesn't define or expose, and for two imports with the same alias, now carry the codes `P702`, `P703` and `P705`.
- **Shadowing is `P709`, reported by punk ([#273](https://github.com/eelcoh/punk/issues/273), [#387](https://github.com/eelcoh/punk/issues/387)).** A function argument, local definition, `case` pattern or lambda argument that reuses a top-level name or a name from `exposing` is `P709` at the local binding, with the line of the other one and a fix that renames the local name and its uses (none when the name is used in a string or a punned record field). It was Roc's `duplicate definition`. An import that exposes a name the module defines itself, or a name another import exposes too, is `P704`.
- **Conformance check of name resolution ([ADR 0029](docs/adr/0029-project-model-and-name-resolution.md), [#387](https://github.com/eelcoh/punk/issues/387)).** CI checks every project again with each import under an alias of its own, and with the main module split in two. The cases where a name changes meaning are listed in `test/conformance-known.txt` until step c ([#388](https://github.com/eelcoh/punk/issues/388)) fixes them. It found a crash: `punk check` panicked when an app's Mongo collections were all in another module; that is now the P304 error it should be.
- **An undefined name is `P708`, reported by punk ([#387](https://github.com/eelcoh/punk/issues/387)).** A lowercase name without a module in front that is not a local name, not defined at the top of the module, not in an import's `exposing` list and not one of Elm's basics is `P708` at the name, before any Roc is written. When exactly one name in scope is close, the error has a fix that changes it (a guess, so `punk fix` leaves it to you). A module with an `exposing (..)` import is not checked yet; there Roc still reports the name. `P704` now also covers types: an import that exposes a type the module defines itself, or one another import exposes too.
- **Imports follow Elm ([ADR 0029](docs/adr/0029-project-model-and-name-resolution.md), [#387](https://github.com/eelcoh/punk/issues/387)).** `import Platform.Element` names the module `Platform.Element`, so `Platform.Element.text` now works. To write `Element.text`, import it `as Element`. The short name without `as` still works in this release, with the warning `P602` and a fix that adds the `as`; the next release makes it an error. The examples, templates, tutorial, skills and `llms.txt` use the `as` form.
- **`punk fix`.** Applies every fix of the app that `punk check --json` marks as `"machineApplicable": true` (P601, P602 and P709 for now), check by check, and formats the files it changed. Run it once to move an app to the new imports. The fix for a missing platform import now writes `import Platform.X as X`.

### Server API

- **Table columns follow the imports' names ([#388](https://github.com/eelcoh/punk/issues/388)).** A column typed by an import's own name is now a column: `U` with `import Platform.Uuid as U`, `T.Posix` with `import Platform.Time as T`, `V` with `import Json.Value as V`. These used to be `P401`, and a table in another module that used them was `P402` where it was queried. A module of the program called `Uuid` doesn't count.

- **Postgres pagination follows Elm ([#309](https://github.com/eelcoh/punk/issues/309)).** `Db.take` with a nonpositive count gives an empty list. `Db.drop` with a nonpositive count leaves the rows intact.
- **Query IR covers joins and grouped queries ([#348](https://github.com/eelcoh/punk/pull/348)).** The compiler records these queries as typed data in `capabilities.json`.
- **Postgres validates query IR at startup ([#346](https://github.com/eelcoh/punk/issues/346)).** Invalid query IR in `capabilities.json` stops the server with `P0502`, including when the database grants are managed separately. Rust hosts now handle the `Result` from `App::with_database`, usually by adding `?`.
- **Postgres executes query IR ([#346](https://github.com/eelcoh/punk/issues/346)).** The server and simulations use the SQL rendered at startup for queries with an IR encoding. A stale manifest fails compilation with `P504`. Run `punk check --schema` after changing a query so the next build includes its IR.
- **Review rendered Postgres queries.** `punk review --queries src/Main.punk` prints each query IR and the SQL the Postgres host renders from it.

### TUI

- **`NO_COLOR` support ([#376](https://github.com/eelcoh/punk/issues/376)).** Added `Colors::NoColor` and `Colors::detect_env(no_color, colorterm, term)` in `punk-tui`: any non-empty `NO_COLOR` resets foreground and background colours while keeping text modifiers (bold, italic, underline, dim) and reversed focus. `Colors::detect` is kept unchanged; `tools/new/tui`, examples, and `test/ui` hosts now pass `NO_COLOR`.

### Security

- **Rust dependencies are checked against RustSec ([#353](https://github.com/eelcoh/punk/issues/353)).** A CI job runs `cargo audit` over every committed lock file and over the crates vendored for Hermit (by their upstream version), on PRs that change dependencies and weekly. Accepted advisories need an entry with a reason and a review date in `.github/rust-audit-exceptions.toml`. See `docs/security.md` (T8).
- **The microVM runtime uses serde_json 1.0.157 ([#378](https://github.com/eelcoh/punk/issues/378)).** `punk-microvm` parses JSON that comes with the image (the OCI bundle config and the image contract); 1.0.153 had RUSTSEC-2026-0649, -0650 and -0659, among them a stack overflow on deeply nested input.

### Documentation

- **README rewritten for today's punk ([#356](https://github.com/eelcoh/punk/issues/356)).** Credits for Elm and Acadia (Evan Czaplicki) and elm-ui (Matthew Griffith), a project-style sample (`punk.toml` + `module Main`) and a server table and queries, a platform table, and links to the tutorial, `llms.txt`, the skills and the ADRs. `test/readme.sh` (in the `compiler` CI job) checks that each sample is a copy of a checked file and that every relative link resolves.

### Testing

- **The server ABI symbol test reads `nm -P` ([#373](https://github.com/eelcoh/punk/issues/373)).** Apple's `nm -u` prints names without the type column, so the test found no imports on macOS. It now uses POSIX output on both platforms and fails if it parses no imports at all.
- **The translator fuzzer's hang watchdog works on macOS ([#359](https://github.com/eelcoh/punk/issues/359)).** It slept with a Linux-only system call, so on macOS it woke at once and reported a timeout during the first case. It now sleeps through `std.Io` and decides a hang by the clock (10 seconds of one case), not by the number of wake-ups.
- **Compiled apps run under valgrind in CI ([#354](https://github.com/eelcoh/punk/issues/354)).** `sh test/memcheck.sh` runs the TUI fixtures, the catalog, the shortener and the server ABI test under valgrind, with a double-free canary that must fail. The `memcheck` job runs on PRs that touch the Roc pin, the translator or a platform, and before the upstream Roc sync pins a new Roc.

## v0.1.10 (2026-12-22)

The TUI release. A terminal app now draws elm-ui's `Element`, with focus, text
inputs, scrolling, tables and overlays; it asks the program that runs it for
typed commands and long jobs; and an existing Rust program can embed it.

### Breaking changes

- **Postgres query expressions have a nesting limit ([#347](https://github.com/eelcoh/punk/pull/347)).** One expression in a `Db` query can nest at most 14 levels deep; a deeper one, which compiled with v0.1.9, now fails `punk check` and `punk build` with `P402`. Long chains of `&&` or `||` are the likely case. Split top-level `&&` conditions into separate `Db.filter` steps, group `||` alternatives with parentheses so that the tree is less deep, and compute values that don't depend on the row before the query. Stored data and migrations are not affected.

### Deprecations

- **The TUI's `View` is deprecated ([ADR 0027](docs/adr/0027-shared-element-ui-layer.md), [#294](https://github.com/eelcoh/punk/issues/294)).** Terminal apps draw an `Element msg` now, elm-ui's API. A view written with `View` still builds and draws the same, but `punk check` warns about it (`P601`; plain `punk check` exits with 2), and `View` goes away in the release after this one. `punk check --json` offers a fix that annotates the view as `Element msg` and imports `Platform.Element`; port the `View` functions as the warning says.

### TUI

- **`Element` and the TUI renderer ([ADR 0027](docs/adr/0027-shared-element-ui-layer.md), [#304](https://github.com/eelcoh/punk/pull/304)).** `Element`, `Font`, `Background`, `Border`, `Events` and `Input` (buttons, text inputs, checkboxes) with focus and Tab, `Element.id` with `Cmd.focus` and `Cmd.blur`, and scrolling with `scrollbarY` and `inView`. The examples, the tutorial's shopping list and `punk new tui` use it; the library example's search is a text input.
- **Host commands and jobs ([ADR 0028](docs/adr/0028-tui-host-commands-and-jobs.md), [#305](https://github.com/eelcoh/punk/issues/305)).** A terminal app asks the program that runs it for work it can't do itself: `Command.define` and `Command.run` for a command with a typed answer, `Command.job`, `Command.start` and `Command.cancel` for a job with progress that runs under a key. `[tui.commands]` in `punk.toml` lists them (`progress = true` for a job, `serial = true` for one at a time), `punk check` holds the code to that list, and `punk build` generates a `Commands` trait for the host crate, so a command without a handler doesn't compile. Wire it with `.with_commands(...)`. The library example copies the marked books to a Kobo this way, and the new example `examples/catalog` with the tutorial page "Ask the host" reads a folder a page at a time, copies files with progress and stop, and recovers from a failed page ([#296](https://github.com/eelcoh/punk/issues/296)). The tutorial's shopping list types new items in an `Input.text`. A host crate made with an earlier `punk new tui` keeps working, and gets the trait by adding the `include!` line of a new `src/lib.rs` and the `tui-commands` step of a new `build.rs`.
- **Embedding a punk TUI app in an existing Rust program ([#318](https://github.com/eelcoh/punk/issues/318)).** Added `examples/embed/` showing a Rust binary that owns `main`, depends on a library-only `.punk/host` crate (`embed-ui`), overrides settings with CLI flags, opens settings on first run, restarts via a host flag after `settings.save` without a new quit API, checks the pinned punk compiler version in `build.rs`, verifies PTY terminal restoration (quit, restart, handler panic), and builds with `--offline` from the vendored host crates. Documented in `platforms/tui/README.md` ("Embedding a punk app in your Rust program").
- **`Element.table` and `Element.indexedTable` ([#319](https://github.com/eelcoh/punk/issues/319)).** Added elm-ui-style aligned tables with `shrink`, `fill`, `fillPortion`, and `px` column widths, cell-width-aware truncation (wide CJK and combining marks) inside `platforms/ui/layout`, and a header row that stays pinned under `Element.scrollbarY`. Bumped the frame format to version 2 (node kind 9). Added layout conformance fixtures in `test/ui/layout` and ported `examples/library` from padded lines to `Element.indexedTable`.
- **Nearby elements and overlays ([#335](https://github.com/eelcoh/punk/issues/335)).** Implemented the accepted [ADR 0027](docs/adr/0027-shared-element-ui-layer.md) amendment: `Element.behindContent`, `Element.inFront`, `Element.above`, `Element.below`, `Element.onLeft`, and `Element.onRight`, with frame format version 3 (node kind 10, attribute tag 14). Nearby elements follow their scrolled parent, clip to the screen, do not affect parent size, clear underlying cells for bordered/backgrounded overlays, and blank split 2-cell wide characters at overlay edges. Focusable `inFront` overlays trap `Tab`/`BackTab` and make background elements inert (with nested scope stacking and focus restoration); apps guard global `Sub.onKey` shortcuts while a dialog is open. Added conformance tests in `test/ui/layout` and `test/ui/inputs`, and a reset confirmation dialog in `examples/embed/`.
- **Colours on any terminal.** An `Element` colour is RGB; on a terminal without truecolor the host draws the nearest of the 256 or of the 16 colours (`punk_tui::Colors`, chosen from `COLORTERM` and `TERM` in the generated `main.rs`).

### Server API

- **Query IR covers more queries ([ADR 0024](docs/adr/0024-query-ir-rendered-by-platform.md), [#213](https://github.com/eelcoh/punk/issues/213)).** Sorting, `Db.take` and `Db.drop`, projections, inserts, updates, deletes, null tests, compound filters, joins and grouped queries are now also recorded as typed query data in `capabilities.json`, so a regenerated file shows a larger diff. Queries still run on the compiler's SQL.

### Toolchain

- **Every module of an app sees the platform ([#339](https://github.com/eelcoh/punk/issues/339), [#344](https://github.com/eelcoh/punk/pull/344)).** A module next to the main module now gets the platform and packages from `punk.toml`, so `Platform.Element`, `Platform.Command`, `Platform.Db` and the others work there as they do in `Main`. Before, such a module failed with Roc type errors. `examples/catalog` and `examples/todos` are split this way. `Model` and `Msg` still have to be defined in `Main` ([#343](https://github.com/eelcoh/punk/issues/343)).
- **A skill for porting Rust terminal apps ([#320](https://github.com/eelcoh/punk/issues/320)).** `punk-port-tui` takes an agent from an inventory of the old app to an embedded punk app with the same behaviour, and lists what the TUI platform can't do yet.

### Known issues

- An app that repeatedly updated a record nested inside two custom types (`EditOverlay (EditReady form)` with `{ form | title = title }`) once showed a corrupted string and once crashed with a double free. It happened during development, and we can't reproduce it on this release, so the cause is unknown. If you see it, keep the record in a field of its own on `Model`, and please add your code to [#338](https://github.com/eelcoh/punk/issues/338).
- `punk check` on a module other than the main one checks it without the app and reports false errors on `Platform` imports; the VS Code extension shows the same errors when you save such a module. Check the main module instead ([#342](https://github.com/eelcoh/punk/issues/342)).
- The Hermit log test is flaky: it sometimes misses a log line, not a request ([#281](https://github.com/eelcoh/punk/issues/281)).
- A Postgres client certificate (`DATABASE_CLIENT_KEY`) is not supported on Hermit yet ([#195](https://github.com/eelcoh/punk/issues/195)).

## v0.1.9 (2026-12-19)

The Server API release. Since v0.1.8 the server platform got a request
lifecycle (typed request needs, wrappers, one error boundary), a request
timeout, and per-request isolation: an overflow, a crash, the request memory
limit, a timeout or a stack overflow now ends only the request that caused it,
on Linux and on Hermit. The same server binary runs as a plain process, in a
container, as a Hermit unikernel, and as a Firecracker microVM.

### Breaking changes

- **Shadowing is rejected ([#258](https://github.com/eelcoh/punk/issues/258)).** A local binding, pattern variable, or parameter may no longer reuse an in-scope name, including a top-level definition. Rename the inner binding when upgrading an affected app.
- **Server apps need a `punk.toml` ([ADR 0012](docs/adr/0012-missing-punk-toml.md), [#176](https://github.com/eelcoh/punk/pull/176)).** A server app with only an inline `app [...]` header is rejected with `P503`. `punk check --json` offers a fix that creates an empty (zero-capability) `punk.toml` next to the app; widen it line by line from the `P501` errors that follow. Single-file `cli` and `tui` programs keep working without one.
- **Requests time out after 30 seconds by default ([ADR 0010](docs/adr/0010-incoming-request-timeout.md), [#171](https://github.com/eelcoh/punk/pull/171), [#172](https://github.com/eelcoh/punk/pull/172)).** A handler that runs past the deadline gets `504 Gateway Timeout`; Postgres, Mongo and outbound HTTP calls share the same budget and are cancelled or rolled back. Set `[limits] request-timeout` in `punk.toml` to change it (zero is rejected).
- **The Postgres host refuses a database schema newer than the app ([ADR 0017](docs/adr/0017-migration-history-and-schema-version-guard.md), [#145](https://github.com/eelcoh/punk/pull/145)).** Rolling back an app binary no longer runs it against a schema it doesn't know: startup stops with `P0405`. `punk check --schema` now also records each `migrate` / `remove table` directive in `migrations/NNNN.punk`; commit those files. The tutorial's migration chapter explains how to recover a database separately from rolling back the app.
- **No prebuilt macOS Intel releases ([#247](https://github.com/eelcoh/punk/issues/247)):** Prebuilt release archives for macOS Intel (`macos-x86_64`) are no longer published. Published releases cover Linux (`x86_64`, `aarch64`) and macOS Apple silicon (`aarch64`). On an Intel Mac, build from source (`zig build` and `sh test/setup.sh` with Zig 0.17.1 and Rust); `install.sh` continues to detect Rosetta shells on Apple silicon and fetch the `aarch64` build.
- **Hermit unikernel secret delivery ([ADR 0026](docs/adr/0026-hermit-secret-channel.md), [#243](https://github.com/eelcoh/punk/issues/243)):** Hermit servers now refuse secrets passed on the kernel command line (`-append` / `boot_args`: `DATABASE_URL`, `DATABASE_OWNER_URL`, `DATABASE_CLIENT_KEY`, `MONGO_URL`, or declared `SETTINGS` keys) and fail closed with no fallback. Use the updated `.punk/host/unikernel.sh` (backed by the new `libexec/punk-secrets` helper) or provide the JSON secret bundle once at startup via `PUNK_SECRETS_URL` (`http://10.0.2.100/...` on QEMU or `http://169.254.169.254/...` via Firecracker MMDS v2).
- **A server's first command-line argument can't be a runc verb ([#280](https://github.com/eelcoh/punk/pull/280)).** Every server binary now checks at startup whether containerd called it as a runtime (see below). A call counts as a runtime call only when known runc global flags are followed by a runc verb, or for a lone `--version` / `-v`. An app that reads its own arguments must not take such a verb as its first argument, or a lone `-v`.
- **Platform hosts use `ambit-roc-abi` ([ADR 0023](docs/adr/0023-ambit-roc-platforms.md), [#254](https://github.com/eelcoh/punk/pull/254)).** The Roc ABI crate moved from `platforms/roc-abi` to `roc/abi` in eelcoh/ambit. Projects created with `punk new` pick this up through their generated host; a host crate that you wrote yourself against `punk-roc-abi` must switch to `ambit-roc-abi`.

### Server API

- **Request lifecycle ([ADR 0025](docs/adr/0025-request-needs-and-middleware.md), [#244](https://github.com/eelcoh/punk/pull/244), [#252](https://github.com/eelcoh/punk/pull/252)).** Declare what a handler needs before it runs: `Http.with!`, `Http.with2!` and `Http.with3!` take `Need` values (`Need.body`, `Need.custom`, ...) and answer with the first failed need's response. `Http.recover!` maps a handler's error to one response, the response builders `Http.json`, `Http.problem` and `Http.noContent` cover the common answers, and `Decode.parse` turns a JSON decoder into a `Need.body` parser (bad bodies become HTTP 400). The examples, the tutorial and the HTTP scaffold use it; the JSON tutorial answers errors as RFC 9457 problem responses. A plain `handle! : Request => Response` still works unchanged.
- **One bad request no longer stops the server ([ADR 0009](docs/adr/0009-request-isolation.md), [ADR 0011](docs/adr/0011-linux-request-stack-overflow.md)).** An integer overflow, a crash, or the request memory limit ends only that request with HTTP 500 ([#149](https://github.com/eelcoh/punk/pull/149)). A stack overflow does the same on Linux x86-64 and AArch64 ([#245](https://github.com/eelcoh/punk/pull/245)) and on Hermit x86-64, under QEMU and Firecracker ([#266](https://github.com/eelcoh/punk/pull/266), [#275](https://github.com/eelcoh/punk/pull/275)).
- **`String.compare` ([#257](https://github.com/eelcoh/punk/pull/257)).** Orders text by UTF-8 bytes (Unicode code points, not locale collation). `compare`, `<`, `>`, `min` and `max` on text now report a `punk check` error that points to it.
- **Postgres client certificates ([#201](https://github.com/eelcoh/punk/pull/201)).** Mutual TLS for the app pool and the migration owner on Linux and in containers, from PEM files or base64 PEM settings. On Hermit, Postgres over TLS with `DATABASE_CA` and DNS names works ([#187](https://github.com/eelcoh/punk/pull/187)); client certificates there are not supported yet ([#195](https://github.com/eelcoh/punk/issues/195)).
- **Query IR, stage 1 ([ADR 0024](docs/adr/0024-query-ir-rendered-by-platform.md), [#277](https://github.com/eelcoh/punk/pull/277), [#283](https://github.com/eelcoh/punk/pull/283)-[#286](https://github.com/eelcoh/punk/pull/286), [#290](https://github.com/eelcoh/punk/pull/290)).** The compiler now also emits Postgres queries as typed query data in `capabilities.json`, and the host checks it at startup. Queries still run on the compiler's SQL while the host's renderer is proven byte-identical (parity tests and fuzzing). Nothing changes for apps.
- **Outbound HTTP keeps cloud metadata and the Hermit secret-channel addresses blocked**, also with `allow_private_ips` ([#251](https://github.com/eelcoh/punk/pull/251)).

### Deployment

- **A server binary is its own microVM runtime ([ADR 0020](docs/adr/0020-microvm-deployment.md), [#280](https://github.com/eelcoh/punk/pull/280)).** When containerd's runc shim calls a punk server binary with runc's arguments, it boots its own Hermit guest under Firecracker, passes declared settings through MMDS (cleared right after "secrets loaded"), stops gracefully on SIGTERM (new requests get 503, running ones finish), and reports the guest's exit status ([#268](https://github.com/eelcoh/punk/pull/268)). Linux release archives include `libexec/punk-microvm`, the same runtime without an app, for one generic `punk` RuntimeClass per node. A `punk` command to build microVM images and the Kubernetes manifests follow later.
- **MongoDB on Hermit ([ADR 0018](docs/adr/0018-mongo-on-hermit.md), [#182](https://github.com/eelcoh/punk/pull/182)).** The Mongo shortener runs as a unikernel. SRV (`mongodb+srv://`) URLs are rejected on Hermit.
- **Hermit hardening:** launcher downloads are pinned and verified ([#202](https://github.com/eelcoh/punk/pull/202), [#216](https://github.com/eelcoh/punk/pull/216)); boot arguments are no longer logged by default ([#197](https://github.com/eelcoh/punk/pull/197)).
- **Containers:** Dockerfile base images are pinned by digest ([#180](https://github.com/eelcoh/punk/pull/180)), and CI builds and runs the Postgres and Mongo scaffolds' images ([#184](https://github.com/eelcoh/punk/pull/184)).

### Toolchain

- **`punk doctor` and `punk setup` ([ADR 0022](docs/adr/0022-toolchain-simplification.md), [#227](https://github.com/eelcoh/punk/pull/227)).** `punk doctor` checks the tools a project needs (`--hermit`, `--docker` for deployment tools) and prints exact fixes; `punk setup` applies them after confirmation (`--yes` for CI).
- **Offline host builds ([#235](https://github.com/eelcoh/punk/pull/235)).** Release archives carry the locked Rust crates of the server and TUI hosts, so `punk new` projects build without downloading crates.
- **Packages:** `punk diff` and `punk bump` enforce semantic versioning from the public API ([ADR 0003](docs/adr/0003-package-versions.md), [#117](https://github.com/eelcoh/punk/pull/117)); packages can expose nested modules such as `Domain.Greeting` ([ADR 0014](docs/adr/0014-nested-public-modules.md), [#178](https://github.com/eelcoh/punk/pull/178)).
- **`punk fmt`:** `then` on its own line after a multi-line `if` condition ([#199](https://github.com/eelcoh/punk/pull/199)), and no blank lines when a bracket continues at column 1 ([#263](https://github.com/eelcoh/punk/pull/263)).
- **Roc** is synced to upstream through the last compatible revision ([#271](https://github.com/eelcoh/punk/pull/271)).
- **Docs:** a porting tutorial and the `punk-port-api` skill for moving an API from Node, Go, Rust, Flask, Gleam or Roc ([#255](https://github.com/eelcoh/punk/pull/255)), and WebAssembly browser examples with a notebook prototype ([#144](https://github.com/eelcoh/punk/pull/144)).

### Known issues

- The Hermit log test is flaky: it sometimes misses a log line, not a request ([#281](https://github.com/eelcoh/punk/issues/281)).
- A Postgres client certificate (`DATABASE_CLIENT_KEY`) is not supported on Hermit yet ([#195](https://github.com/eelcoh/punk/issues/195)).
