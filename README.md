# punk-lang

> punk-lang is a programming environment for building AI-generated
> applications that humans can understand, compilers can constrain, and
> infrastructure can safely operate.

Agents write most of the code; people read it, design it and review it. So
punk limits what an agent can do instead of asking it to behave: design rules
the compiler enforces (no `crash`, only literal SQL, a policy on every table
that becomes row-level security in Postgres), effects only through the
capabilities a platform hands out, and errors that `punk check --json` gives
to an agent with a code and a place. What that does and doesn't protect
against, threat by threat, is in [docs/security.md](docs/security.md).

Underneath is punk-lang, a language of its own for real applications,
inspired by the syntax and habits of [Elm](https://elm-lang.org) (whitespace,
`f a b`, `|>`, `case ... of`, `Maybe`, hand-written JSON decoders, The Elm
Architecture). It currently uses [Roc](https://www.roc-lang.org) as its
compiler backend, with Rust hosts on [ambit](https://github.com/eelcoh/ambit).
punk owns its language, rules, documentation and package interfaces; the
backend is replaceable ([ADR 0034](docs/adr/0034-punk-language-and-backends.md)).
The aim: if it compiles, it runs.

The language and its command are called `punk`, and its files end in
`.punk`. "punk-lang" is the name to search for. It started as "punkroc", a
name that points at Roc, the compiler it is built on, and was later cut short
to `punk`.

An app is a folder with a `punk.toml`, which names the platform and what the
app may do, and its modules:

<!-- readme-sample: examples/readme/punk.toml -->
```toml
# The README's first sample (test/readme.sh keeps the two the same).

[app]
platform = "cli"

# Only what is on; this app may do nothing else.
[capabilities]
```

<!-- readme-sample: examples/readme/src/Main.punk -->
```elm
module Main exposing (main!)

import Platform.Stdout as Stdout


double : Int -> Int
double x =
    x * 2


main! : List Str => {}
main! _ =
    [1, 2, 3]
        |> List.map double
        |> List.map String.fromInt
        |> String.join ", "
        |> Stdout.line!


expect double 21 == 42
```

`punk run` prints `2, 4, 6`, and `punk test` runs the `expect`.

On the server platform a table and its policy are part of the program, and a
query is a pipeline over it that the compiler checks and Postgres runs under
row-level security (from [the tutorial's notes API](docs/tutorial/src/notes-api.md)):

<!-- readme-sample: examples/tutorial/notes/src/Main.punk#table -->
```elm
type alias Note =
    { id : Uuid
    , title : Str
    , body : Str
    , created : Posix
    }


-- The notes, one row each. Everyone may do everything: this API has no
-- users yet.
table notes : Note
    key id
    read everyone
    insert everyone
    update everyone
    delete everyone
```

<!-- readme-sample: examples/tutorial/notes/src/Main.punk#queries -->
```elm
allNotes : Db.Query (List Note)
allNotes =
    notes
        |> Db.sortByDescending (fn note = note.created)
        |> Db.all


findNote : Uuid -> Db.Query (Maybe Note)
findNote id =
    notes
        |> Db.filter (fn note = note.id == id)
        |> Db.first


removeNote : Uuid -> Db.Query Int
removeNote id =
    notes
        |> Db.filter (fn note = note.id == id)
        |> Db.delete
```

## Platforms

| Platform | For | Status |
| --- | --- | --- |
| `cli` | command-line programs and scripts | ready |
| `server` | JSON APIs on Postgres or Mongo, as a container or a Hermit unikernel ([security](docs/security.md), [ADR 0020](docs/adr/0020-microvm-deployment.md)) | ready |
| `tui` | terminal apps in The Elm Architecture, drawn with an `Element` layer ported from elm-ui ([ADR 0027](docs/adr/0027-shared-element-ui-layer.md)) | ready |
| `browser` | web pages with the same `Element` layer, as WebAssembly: HTTP, routes, storage, the clipboard, links and images, under a strict Content-Security-Policy ([ADR 0030](docs/adr/0030-browser-effects.md), [tutorial](docs/tutorial/src/browser.md)) | new in v0.1.12 |
| `text` | one pure function from text to text as WebAssembly, for Node, VS Code extensions and web pages ([README](platforms/text/README.md)) | new in v0.1.12 |

## Install

Prebuilt releases are published for **Linux (x86-64 and arm64)** and **macOS on
Apple silicon**, without Zig or Rust. Linux requires **glibc 2.36 or newer**
(Debian 12 or later), on both architectures. The installer checks this before
downloading or changing an installation; musl-only distributions need a source
build. Linux release tools are built on Debian 12 and tested there with a
fresh CLI app:

```
curl -fsSL https://raw.githubusercontent.com/eelcoh/punk/main/install.sh | sh
```

This installs the latest release in `~/.punk` (the compiler, the platforms,
the packages and `llms.txt`), links `punk` into `~/.local/bin`, and checks
the download against the release's `SHA256SUMS` first. On an Intel Mac,
[build from source](#build-the-compiler-from-source) with Zig 0.17.1 and Rust
(no prebuilt `macos-x86_64` release archive is published). `PUNK_VERSION`,
`PUNK_HOME` and `PUNK_BIN_DIR` change what and where (see `install.sh`).
Releases are made by `.github/workflows/release.yml` on a `v*` tag; what
changed in each is in the [CHANGELOG](CHANGELOG.md).

Then make an app or a package with its `AGENTS.md` and punk's skills:

```
punk new cli hello
cd hello                        # punk.toml and src/Main.punk
punk run
punk run -- Ada                 # Hello, Ada!
punk run -- --name Ada          # Hello, Ada!
punk build                      # build/hello
```

CLI apps receive startup arguments as a `List Str` in `main!`.
Server apps include them in their startup settings with `Config.arguments`.
Set a CLI setting with `PUNK_ENV_NAME=value` and read it with
`Platform.Env.get! "NAME"`. Server settings use the `Platform.Config`
decoder and the host's `SETTINGS` allowlist.

See [ADR 0006](docs/adr/0006-startup-arguments.md) for the startup interface
and how to migrate CLI apps that use `main! ()`.

`punk new tui counter` and `punk new server hello-http` use the same project
commands and need Rust for their hosts. The server starts with a JSON
endpoint and no database. Choose `punk new server --db postgres notes` for
Postgres wiring, migrations and database-backed tests.
`punk new browser my-page` starts a web page; `punk build` writes it to
`build/` as static files, and it needs only punk.
`punk new package my-library` creates a library with a public API test.
`punk new workspace pool` creates one repository with a server, a web page
and the library they share. At its root `punk check`, `build`, `test`, `fmt`
and `fix` go through all of them.
`punk new text greeter` creates a text module: one pure function from text
to text as WebAssembly, with a loader for Node, VS Code extensions and web
pages (see [platforms/text](platforms/text/README.md)).
A build from this repository uses its in-tree platforms.

For VS Code there is an extension in `editors/vscode/` (and as a `.vsix` with
each release): highlighting, `punk fmt` on save, and the problems of
`punk check --json`.

## Learn it, or let an agent write it

- [The tutorial](docs/tutorial/src/introduction.md) goes from zero to a JSON
  API on Postgres, in a container and as a unikernel, and then to a terminal
  app and a web page.
- [`llms.txt`](src/punk/llms.txt) is the language reference for agents; a
  release installs it as `~/.punk/llms.txt`.
- [`skills/`](skills/README.md) holds an agent skill per kind of task, and
  every `punk new` app gets an `AGENTS.md`.
- [The ADRs](docs/adr/README.md) record why punk is the way it is.

## Toolchains by role

| Role | Tools |
| --- | --- |
| CLI app, web page, text module or package developer | The punk release |
| Server or TUI app developer | punk and the Rust toolchain pinned in `.punk/host/rust-toolchain.toml` |
| Hermit deployment | The server tools, the Hermit Rust standard library, and QEMU |
| Container deployment | Docker in addition to the project tools |
| Compiler contributor | Zig 0.17.1 and Rust for the compiler’s SQL renderer and host tests, with Postgres or Mongo for database tests |
| Host-only contributor | The pinned Rust toolchain and a punk release selected with `PUNK` |

Run `punk doctor` in a project to check its tools. Use `punk setup` to
apply the fixes after confirmation. Add `--hermit` or `--docker` to check
the deployment tools. CI can confirm installations with `punk setup --yes`.

For host-only changes, set `PUNK=/absolute/path/to/punk` when running Cargo
from the host directory. Cargo uses that released compiler to build the app.

## Build the compiler from source

See [the compiler README](src/punk/README.md) for the Zig version.

```
zig build                       # the compiler, as zig-out/bin/punk
sh test/setup.sh                # the hosts of the platforms, once
zig-out/bin/punk examples/elm.punk
zig-out/bin/punk check examples/elm.punk
zig-out/bin/punk fmt examples/elm.punk
```

To use the branch you have checked out as your own `punk`, install it:

```
sh tools/install-local.sh
```

It builds the compiler and the hosts, and installs them in `~/.punk` next to
the versions you have. It ends with the command that brings the previous one
back. The build is the quick one (Debug), so the compiler is slower than a
release; `--release` builds it as a release does. A `[workspace]` with
`punk = "dev"` accepts such an install. The `Dockerfile` that `punk new`
writes doesn't: it downloads a published release.

## What is where

| | |
|---|---|
| `src/punk/` | punk's frontend: parser, project model, resolved names, rules, query IR, migrations, formatter and current Roc source emitter ([README](src/punk/README.md)) |
| `src/punk/roc/` | the integration with Roc's compiler internals |
| `src/punk/llms.txt` | the language reference for agents |
| `platforms/cli`, `server`, `tui` | the platforms: their API and their Rust host |
| `platforms/ui` | the `Element` layer the UI platforms share: its modules and the layout rules |
| `platforms/browser`, `text` | the WebAssembly platforms: their API, their Rust host, and the DOM shim or the JavaScript loaders |
| `packages/json` | Elm-style `Json.Decode` / `Json.Encode` |
| `packages/markdown` | Markdown to blocks, and to views with a renderer the app writes |
| `examples/` | example apps, and the golden tests' programs |
| `skills/`, `templates/` | agent skills per task (`SKILL.md`), and an `AGENTS.md` per platform for new apps |
| `docs/adr/` | the architecture decisions |
| `docs/security.md` | the security model: trust boundaries, what punk promises per threat and per deployment target, known gaps |
| `docs/tutorial/` | the tutorial (mdBook; its code is included from `examples/`) |
| `docs/site/` | the homepage and the GitHub Pages build |
| `editors/vscode/` | the VS Code extension ([README](editors/vscode/README.md)) |
| `bench/agent/` | a benchmark of agents changing the same app in punk, TypeScript and Go |
| `install.sh`, `tools/release/` | installing a release, and packing one |
| `tools/install-local.sh` | building and installing the branch you have checked out |
| `tools/new/` | `punk new`: the new app per platform |
| `test/` | golden tests, setup of the hosts, everything CI runs (`test/ci.sh`) |

## How it fits together

Today's Zig frontend emits Roc source for the backend to compile. The
compiled app talks to its Rust host on ambit through the platform ABI.
An owned typed program IR would come before that source boundary; it is
future work, with any backend change evaluated separately under ADR 0034.
[How punk is built](docs/tutorial/src/architecture.md) explains the roles of
Zig, Roc and Rust, where each sits, and which tools you need.

## Roc

Roc is the current backend and final type checker; punk's own type checker
runs in shadow. Type errors still come from Roc and are translated back to
punk's source. Own type diagnostics need a separate accepted decision under
[ADR 0021](docs/adr/0021-keep-roc-as-backend.md#the-next-step-out-of-the-shadow).
Keeping Roc or replacing it is a later choice based on the measurements and
conformance tests specified in ADR 0034. Compatibility with arbitrary Roc
packages is not a goal; Roc packages need reviewed punk-facing interfaces.

Roc is a Zig dependency in `build.zig.zon`, pinned by
hash to a commit of [eelcoh/roc](https://github.com/eelcoh/roc)'s `punkroc`
branch: upstream Roc plus a few marked places where it calls punk's seam.
Twice a month CI merges upstream Roc into that branch, runs all of punk's
tests with it, and opens a PR here that moves the pin, only when they pass.
Nothing goes to upstream Roc (roc-lang/roc): no PRs, issues or comments.

## Credits

punk stands on other people's work. It credits their designs; none of them
endorses punk.

- **[Elm](https://elm-lang.org)**, by Evan Czaplicki: the syntax, the habits,
  The Elm Architecture and the tone of the error messages. When in doubt, punk
  follows Elm.
- **Acadia**, also by Evan Czaplicki: the idea behind punk's query language,
  queries as typed pipelines in the language instead of SQL in strings
  ([Rethinking database programming](https://acadia.engineering/blog/rethinking-database-programming)).
- **[elm-ui](https://github.com/mdgriffith/elm-ui)**, by Matthew Griffith:
  the `Element` API that punk's terminal apps draw with, and later its web
  apps.
- **[Roc](https://www.roc-lang.org)**: the compiler that punk's translator
  sits in front of (see [Roc](#roc) above).
- **[ambit](https://github.com/eelcoh/ambit)**: the Rust runtime the
  platforms' hosts are built on.

## License

[UPL-1.0](LICENSE), the same as Roc's.
