# A server and a web page in one repository

A web page and its server send each other JSON. When each has its own idea
of that JSON, a renamed field shows up when a visitor presses a button. In
a workspace both import one library with the type, the encoder and the
decoder, and the compiler checks both apps against it.

## Make it

```sh
punk new workspace pool
cd pool
```

```text
pool/
  punk.toml               the members and the release of punk
  apps/server/            the API, a server app
  apps/browser/           the web page, a browser app
  libs/contract/          what they share
  infra/ tools/ tests/    empty, for what the repository needs besides punk
```

The `punk.toml` at the root says which apps there are and which release of
punk all of them are written for:

```toml
[workspace]
punk = "v0.1.13"
members = ["apps/server", "apps/browser"]
```

A folder in `libs/` isn't listed. It is a member because its `punk.toml`
has a `[package]`.

## The contract

`libs/contract/src/Prediction.punk` has the prediction of a football match:

```punk
{{#include ../../../tools/new/workspace/contract/src/Prediction.punk}}
```

The tests at the end are the point of the library. The first says that one
app reads what the other writes. That alone would miss a field that is
renamed on both sides, while people still have the old page open, so the
second reads a fixed JSON text. The others are input from someone who
doesn't use your page.

Both apps name the library in their `punk.toml`, by its folder:

```toml
[packages]
Contract = "contract"
```

and import it as `Contract.Prediction`. This is the server's route:

```punk
{{#include ../../../tools/new/workspace/server/src/Predictions.punk}}
```

The page encodes with `Prediction.encode` and reads the answer with the same
decoder. Rows of the database and the model of the page don't belong in the
library: they can change without the other app knowing.

A library can't do anything by itself. It has no `Platform` imports and no
rights, so `libs/contract` can't open a file on a server that uses it.

## Work from the root

```sh
punk check
punk test
punk build
```

Each command goes through all members, first the library and then the apps
that use it. A line says which member is next (the lists of arithmetic that
can fail, at the start of each check, are left out here):

```text
── libs/contract
No errors found in 31ms for libs/contract/src/main.roc
── apps/server
No errors found in 97ms for apps/server/src/Main.punk
── apps/browser
No errors found in 74ms for apps/browser/src/Main.punk
```

`punk fmt` and `punk fix` work the same way. In the folder of a member, a
command does that member only, which is quicker while you work on it. An app
runs in its own folder: `cd apps/server && punk run`.

## Change the contract

Add a field to `Prediction`, say `joker : Bool`. `punk check` first
complains about the library, until its decoder gives the field too. (Don't
forget the encoder: the round trip in `punk test` finds that one.) Then it complains about each place in the apps that makes a prediction
without it. When those are right, one message is left:

```text
apps/server/.punk/capabilities.json:1:1: P806: the record of what apps/server uses is from before a change in libs/contract: run `punk check --schema` in apps/server or at the root, and review and commit the change
```

`.punk/capabilities.json` is the record of what the server may do and what
it is made of. For a library it has the path and a hash of the sources:

```json
"Contract": { "path": "libs/contract", "sha256": "77925555fa71…" }
```

So a change in shared code shows in the review of every server that uses it,
also when nothing in the server's own folder changed. Write the new record
and commit it with the change:

```sh
punk check --schema
```

The test with the fixed JSON fails too: pages from before the change don't
send a `joker`. Let the decoder accept a prediction without one, and the
test passes without a change to its text.

## Add a member

- **An app:** `punk new cli report apps/report`, and `"apps/report"` in
  `members`.
- **A library:** a folder in `libs/` with a `punk.toml`:

  ```toml
  [package]
  source-dir = "src"
  exposes = ["Points"]
  ```

  `exposes` lists the modules that others can import. Its name is the name
  of the folder, so an app writes `Scoring = "scoring"` for `libs/scoring`.

The server starts without a database. `punk add db postgres` in
`apps/server` adds one, as in [the notes app](notes-api.md).

## Build a container

`apps/server/Dockerfile` builds a static musl binary on a non-root distroless
image, using the workspace root as the Docker build context so it can read
`[workspace] punk` and copy the libraries the server depends on:

```sh
docker build -f apps/server/Dockerfile -t server .
```

The root `.dockerignore` keeps `.git`, build outputs, `infra/`, `tools/`,
`tests/`, and secrets out of the context, and the Dockerfile copies only
`apps/server` and the `libs/` packages it uses (not `apps/browser` or unused
libraries), so changes elsewhere in the repository do not invalidate the server
image's build cache. When the server starts depending on another library under
`libs/`, add a `COPY libs/<name> ./libs/<name>` line to its Dockerfile.


## A Rust host in the same repository

A mixed punk-lang repository can keep its existing Rust host outside the
punk app. For `apps/ui`, write:

```toml
[app]
platform = "tui"
host = "ui-host"
```

This selects `rust/ui-host/Cargo.toml`. A path with `/`, such as
`../../rust/ui-host`, is relative to the app's manifest. The crate must
remain inside the workspace after resolving symlinks. Missing or escaping
hosts are errors; they never select `.punk/host` instead. Selecting a host
changes no capability grants.

Use a Cargo workspace at `rust/Cargo.toml`, with host crates outside
`rust/apps/` because ambit forbids build scripts on app crates. A host based
on the current generated `build.rs` accepts `PUNK_APP_DIR` for its member.
Set it for direct Cargo builds in `rust/.cargo/config.toml`:

```toml
[env]
PUNK_APP_DIR = { value = "../apps/ui", relative = true }
```

With several punk members sharing `rust/`, a direct Cargo build supports
only the member named by this `PUNK_APP_DIR`; `punk build` works for each
member. Supporting several members from direct Cargo builds belongs to the
shared `punk-build` follow-up.

Then `cd apps/ui && punk build` and
`cd rust && cargo build --manifest-path ui-host/Cargo.toml` compile the same
app and check the same workspace release pin. `punk build` also passes the
absolute entry point and capability record to Cargo. When moving a
previously generated `.punk/host`, update its build script, correct relative
Cargo dependency paths and put its pinned Rust toolchain in `rust/`.
