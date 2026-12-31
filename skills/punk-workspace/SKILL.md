---
name: punk-workspace
description: Use in a repository whose root punk.toml has a [workspace], when a change touches more than one app or a library in libs/, when adding an app or a shared library, or when starting a repository with punk new workspace.
---

# Work in a punk workspace

A workspace (ADR 0032) is one repository with several punk apps and the
libraries they share. The root `punk.toml` has only a `[workspace]`: the
release of punk and the apps. Every folder in `libs/` with a `[package]` in
its `punk.toml` is a member by itself.

```
punk new workspace pool    # apps/server, apps/browser, libs/contract
```

## Commands

| Where | What it does |
|---|---|
| at the root | every member, the libraries before the apps that use them |
| in a member's folder | that member |
| with a file | that file, in the context of the member it is in |

`punk check`, `build`, `test`, `fmt` and `fix` work this way. `punk run` runs
one app, in its folder. At the root a line `── apps/server` stands above what
a member says, and the last line lists the members that failed. An app whose
library doesn't compile is skipped: fix the library first.

`punk check --json` is for one app: run it in the app's folder.

## Change what the apps share

1. Change the type and its codec in `libs/contract`, with its tests: a round
   trip, a fixed JSON text, and wrong input.
2. Keep the fixed text as it is. When its test fails, pages and clients from
   before the change break. Add an optional field instead of renaming one,
   or ask.
3. `punk check` at the root shows which apps have to follow.
4. `punk check --schema` at the root writes the new hash of the library in
   the server's `.punk/capabilities.json`. Commit it with the change.
5. `punk fmt`, `punk check`, `punk test` and `punk build` at the root.

`punk test` in an app runs the `expect`s of that app only. Those of a library
run in the library's folder, and at the root, where every `expect` runs once:
after a change in `libs/`, test at the root.

## Add a library

1. Make `libs/<name>/punk.toml`. The name of the folder is the name of the
   package: lowercase letters, digits and `-`, and not a bundled package
   (`json`, `markdown`).

   ```toml
   [package]
   source-dir = "src"
   exposes = ["Points"]

   [packages]
   Json = "json"
   ```

2. Write `libs/<name>/src/Points.punk`. Only modules in `exposes` can be
   imported from outside. There is no `main.roc` to write.
3. In each app or library that uses it: `Scoring = "scoring"` under
   `[packages]`, and `import Scoring.Points as Points`.

Move code to a library when two apps need the same rule or the same JSON.
Rows of the database and the model of a page stay in their app.

## Add an app

`punk new <kind> <name> apps/<name>`, then add `"apps/<name>"` to `members`.
The new folder has its own `AGENTS.md`, `README.md` and `.claude/skills/`;
delete those that the root has already. A new server (`punk new server`) gets a
workspace-context `Dockerfile` and uses the root `.dockerignore`.

## Use an existing Rust host

For an embedded TUI or a server, `[app] host = "ui-host"` selects
`rust/ui-host/Cargo.toml`. A value containing `/` resolves from the member:
`host = "../../rust/ui-host"`. The crate must stay inside the workspace,
even through symlinks. An invalid explicit host is an error, and selecting a
host adds no capabilities. Leave `host` out to use `.punk/host` as before.

Keep one Cargo workspace in `rust/Cargo.toml`. Put host build scripts in
`rust/ui-host`, outside `rust/apps/` (ambit forbids app build scripts).
`punk build` passes the member root, entry point and capability record to
Cargo. An existing host based on the generated `build.rs` uses
`PUNK_APP_DIR` to locate the member when built directly with Cargo. For
`apps/ui`, configure `rust/.cargo/config.toml`:

```toml
[env]
PUNK_APP_DIR = { value = "../apps/ui", relative = true }
```

With several punk members sharing `rust/`, a direct Cargo build supports
only the member named by this `PUNK_APP_DIR`; `punk build` works for each
member. Supporting several members from direct Cargo builds belongs to the
shared `punk-build` follow-up.

Then `cd apps/ui && punk build` and
`cd rust && cargo build --manifest-path ui-host/Cargo.toml` use the same
member and root release pin. Update the host's generated build script when
moving an older `.punk/host`; it must support `PUNK_APP_DIR`. Adjust any
relative Cargo dependency paths for the new host location. Put the pinned
Rust toolchain in `rust/` so both invocations select it.

## Build a container

Build a workspace server image from the workspace root:

```sh
docker build -f apps/server/Dockerfile -t server .
```

The Dockerfile reads `[workspace] punk` from the root `punk.toml` and copies
only that server and the `libs/` packages it depends on. When a server starts
depending on another library under `libs/`, add a
`COPY libs/<name> ./libs/<name>` line to its `Dockerfile` (after updating
`punk.toml` and running `punk check --schema`).

## When it says

| Code | Usual cause | Usual fix |
|---|---|---|
| `P801` | a member that isn't there, is listed twice or lies outside the workspace; a library with the name of a bundled package | correct `members`, or rename the folder |
| `P802` | this punk is not the release in `[workspace] punk`, or a member names one | install that release; don't change the pin on your own |
| `P803` | a name under `[packages]` that is no folder in `libs/` and no bundled package | the hint has the closest name |
| `P804` | libraries that use each other in a circle | move what both need to a third |
| `P805` | a library that imports `Platform` or has `[capabilities]` | pass the value in from the app |
| `P806` | the server's record is from before a change | `punk check --schema`, and commit the record |

Done means: the four commands of step 5 pass at the root, and `git status`
shows no record you forgot.
