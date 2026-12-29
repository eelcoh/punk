# @app@

A [punk-lang](https://github.com/eelcoh/punk) workspace: a server and a web
page that share the JSON they send each other.

```
punk.toml         the members, and the release of punk they are written for
apps/server/      the API
apps/browser/     the web page
libs/contract/    the prediction and its JSON, which both apps import
infra/            for deployment and routing
tools/            for scripts
tests/            for tests across the apps
```

## Work on it

The server needs Rust: <https://rustup.rs>. In this folder, each command
goes through all members, the libraries first:

```sh
punk check                # also: is the server's record up to date?
punk test
punk build
punk fmt
punk fix
```

`punk test` runs the tests of a library again with every app that uses it,
so one failing `expect` in `libs/` shows up more than once.

In the folder of a member the same command does that member only. An app
runs in its own folder:

```sh
cd apps/server && punk run        # http://localhost:8080
```

`apps/browser/build/` has the page after `punk build`. The page sends its
predictions to its own origin, so one web server gives the browser both the
page and the API. With [Caddy](https://caddyserver.com), in the file
`infra/Caddyfile`:

```
localhost:8000 {
    reverse_proxy /predictions localhost:8080
    reverse_proxy /scores localhost:8080
    root * apps/browser/build
    file_server
}
```

## Change the contract

`libs/contract` has no platform and no rights. After a change there, run
`punk check --schema`. It updates `apps/server/.punk/capabilities.json`, the
record of what the server uses, with the library's new hash. Until then
`punk check` and `punk build` fail (P806), so a change in shared code always
shows in the review of the server.

The test with a fixed JSON text is there for the pages people still have
open. When it fails, an older page and the new server no longer understand
each other.

## Build a container

Build the server image from the workspace root so the Dockerfile can read
`[workspace] punk` and copy `libs/contract` (without copying `apps/browser`,
`infra/`, or `tools/`):

```sh
docker build -f apps/server/Dockerfile -t server .
```

When `apps/server` starts depending on another library under `libs/`, add a
`COPY libs/<name> ./libs/<name>` line to `apps/server/Dockerfile`.

## Add a member

- **An app:** `punk new cli report apps/report`, and `"apps/report"` in
  `members` in `punk.toml`. A new server (`punk new server api apps/api`) gets
  its own workspace-context `Dockerfile`.
- **A library:** a folder in `libs/` with a `punk.toml` that has a
  `[package]`. An app uses it by the name of the folder:
  `Scoring = "scoring"` under `[packages]`.

`AGENTS.md` and `.claude/skills/` describe the workflow for agents.

