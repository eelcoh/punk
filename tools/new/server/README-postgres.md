# @app@

A JSON API in [punk-lang](https://github.com/eelcoh/punk), with Postgres.
The entry point is `src/Main.punk`. `punk check --schema` generates
`src/schema.sql` and `.punk/capabilities.json`. The Rust host in `.punk/host/`
wires up the database, listener, and app settings.

## Run it

You need Rust (<https://rustup.rs>) and Postgres. On a Mac with Homebrew:

```
brew install postgresql@17
brew services start postgresql@17
export PATH="$(brew --prefix postgresql@17)/bin:$PATH"
createdb @app@               # the database
createuser @crate@_app       # the role the app connects as
punk run
```

and in another terminal:

```
curl localhost:8080/hello
```

Without settings the server uses the database `@app@` on this computer, makes the tables as
you, and connects as `@crate@_app`. Elsewhere, set `DATABASE_OWNER_URL` (the role that owns the
tables), `DATABASE_URL` (the app's role, not a superuser) and `PORT`.

## Settings

The app's own settings (a base URL, an API key) are environment variables. `src/Main.punk` says
which ones it needs and what type each one is, with its `settings` decoder:

```
type alias Settings =
    { apiKey : Secret
    }

settings : Config.Decoder Settings
settings =
    Config.map (fn apiKey = { apiKey = apiKey }) (Config.secret "API_KEY")
```

and `.punk/host/src/lib.rs` lists their names in `SETTINGS`: the server lets the app read those
and no other environment variables. A setting that is missing or doesn't fit stops the server
when it starts, with a message for each one. A `Secret` can't be turned into text, so it can't
end up in a log or a response.

Use `punk run -- Ada` to pass startup arguments to the app. Include
`Config.arguments` in its settings decoder to pass the list to `handle!`.
The built executable accepts those arguments directly as in `./build/@app@ Ada`.

## In a container

`Dockerfile` builds the server as one static program on an image with nothing else in it
(distroless, as a user without rights). The database runs elsewhere: give the container its
URLs.

```
docker build -t @app@ .
docker run --rm -p 8080:8080 \
    -e DATABASE_OWNER_URL='postgres://owner:...@db.example.com/@app@' \
    -e DATABASE_URL='postgres://@crate@_app:...@db.example.com/@app@' \
    @app@
```

A database that isn't on the same computer gets TLS, and its certificate is checked against
the authorities browsers trust. Add `sslrootcert=/certs/ca.pem` to the URLs (and
`-v "$PWD/certs:/certs:ro"`) or pass `DATABASE_CA` (base64-encoded PEM, replacing the bundled
roots) for a database with a certificate authority of its own, or `sslmode=disable` for one
on a private network without TLS.

For Postgres client-certificate authentication, set `sslcert=/certs/client.pem`
and `sslkey=/certs/client.key` in each connection URL and mount the files
read-only. Alternatively set `DATABASE_CLIENT_CERT` and `DATABASE_CLIENT_KEY`
to base64-encoded PEM. The environment values apply to both connections, so
authorize the shared certificate for both roles in Postgres. Use URL parameters
when the roles need different identities. TLS is required when you supply
a client identity. Hermit support depends on its runtime secret channel.

## As a unikernel

The same server runs as a [Hermit](https://hermit-os.org) unikernel: the app,
its server and a small kernel in one image of a few MB, booted in QEMU, with
no operating system around it (`.punk/host/src/hermit.rs`). You need QEMU (on a
Mac: `brew install qemu`):

```
sh .punk/host/unikernel.sh
```

It builds the image (the first time it also adds Rust's standard library for
Hermit) and boots it, on http://localhost:8080 as before. Without settings it
uses Postgres on this computer, which the VM reaches at 10.0.2.2; elsewhere,
set `DATABASE_URL` and `DATABASE_OWNER_URL` (and place `ca.pem` next to
`punk.toml` or set `DATABASE_CA` at build time if the database uses a custom
certificate authority). Kernel and loader logs default to `Warn` so secrets on
`-append` are not printed to the serial console; set
`HERMIT_LOG_LEVEL_FILTER=Info` to turn verbose boot logs back on for local
debugging. The kernel command line remains visible on the VM host (process list
and VM configuration), so treat the host as trusted.

## Change it

```
punk fmt src/Main.punk
punk check src/Main.punk                # fix the first problem, repeat
punk check --schema src/Main.punk       # after changing a table: a new version in schema.sql
punk test                           # API tests and simulations with PUNK_TEST_POSTGRES
punk build                          # build/@app@
```

The tests are in `src/Main.punk`, in punk itself. `expect` tests the pure functions (`punk test
src/Main.punk` runs them). `expect! "name"` sends requests to the app, on a database of its own,
with `Sim.request!` and checks the answers with `Sim.equal!` and `Sim.check!`; `Sim.migrate!`
and `Sim.sql!` set up rows as they were before a migration. `simulations` go further: a world
the test controls, with `Sim.together!` (requests at the same time), `Sim.advance!` (the clock)
and `Sim.down!`/`Sim.up!` (outages), each run with 20 seeds. `punk test` runs the
`expect!` tests and simulations through `.punk/host/tests/punk.rs`. Use
`PUNK_ONLY=<part of a name>` to select tests. If a simulation fails, use
`PUNK_SIM_SEED=<seed> punk test` to replay the reported seed.

The server applies new versions of `src/schema.sql` when it starts.

`AGENTS.md` is for coding agents, and `.claude/skills/` has punk's skills.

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
