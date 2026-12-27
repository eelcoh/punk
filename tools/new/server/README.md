# @app@

A JSON API in [punk-lang](https://github.com/eelcoh/punk). The app starts
at `src/Main.punk`. Its Rust host lives in `.punk/host/`.

## Run it

Install Rust with <https://rustup.rs>, then run this in the project directory.

```sh
punk run
```

In another terminal, try `curl http://localhost:8080/hello`. Set `HOST`
or `PORT` to change the default listener at `127.0.0.1:8080`.

## Change it

```sh
punk fmt src/Main.punk
punk check src/Main.punk
punk test                 # runs the API tests and simulations in memory
punk build                # writes build/@app@
```

Use the `settings` decoder in `src/Main.punk` and the `SETTINGS` allowlist
in `.punk/host/src/lib.rs` to configure the app from environment variables.
For example, add `GREETING` to the allowlist, decode it with
`Config.text "GREETING"`, and start the app with
`GREETING=Hello punk run -- Ada`. Combine the text decoder with
`Config.arguments` to include the argument list in the settings passed
to `handle!`. A built executable accepts arguments directly as in
`./build/@app@ Ada`.

`punk check --schema src/Main.punk` updates the capability report when the
app's capabilities change.

`punk new server --db postgres @app@` creates a starter with Postgres
wiring, migrations and database-backed simulations.


## Host probes

The host reserves `/livez` and `/readyz` before the app router. Both return
an empty body: liveness is 200 while the listener answers, and readiness
is 503 during startup, then 200 when settings and secrets are loaded,
migrations are complete, and every declared database answers a ping.
Database failures make readiness 503; recovery restores 200 without a
restart. Results are shared across workers for one second, including
failures, so probe bursts do not flood the database. While startup is
pending, all app paths return an empty 503. Startup errors still terminate
the process with the original error.

Change the paths in `punk.toml`, then run `punk check --schema` and rebuild:

```toml
[server]
liveness = "/health/live"
readiness = "/health/ready"
```

Paths must differ and be absolute, without escapes, empty segments, query
or fragment. `punk check` reports P507 for explicit literal route patterns
or path comparisons that collide. Dynamic routes and catch-all branches
are allowed, but never receive the host's reserved paths. The same probes
work in containers and on Hermit. Configure the orchestrator's HTTP probes;
the distroless image has no shell or HTTP client for a Docker HEALTHCHECK.

## Deploy it

Run `punk build` first to create the Cargo lockfile for the container build.

```sh
docker build -t @app@ .
docker run --rm -p 8080:8080 @app@
```

With QEMU installed, `sh .punk/host/unikernel.sh` builds and boots the app as
a [Hermit](https://hermit-os.org) unikernel.

`AGENTS.md` and `.claude/skills/` describe the workflow for agents.
